import AppKit
import CryptoKit
import Foundation
@preconcurrency import GatewayCore
import Observation

/// String-keyed secret slot for the cloud device token. `IOSCredentialSideTable` in production,
/// a memory fake in tests/previews.
protocol DesktopCloudTokenStore: Sendable {
    func load(key: String) -> String?
    @discardableResult func store(key: String, value: String) -> Bool
    @discardableResult func delete(key: String) -> Bool
}

struct DesktopCloudKeychainTokens: DesktopCloudTokenStore {
    func load(key: String) -> String? { IOSCredentialSideTable.load(key: key) }
    @discardableResult func store(key: String, value: String) -> Bool {
        IOSCredentialSideTable.store(key: key, value: value)
    }
    @discardableResult func delete(key: String) -> Bool { IOSCredentialSideTable.delete(key: key) }
}

// MARK: - Remote config view model (never carries secret values)

/// The cloud's non-secret configuration status (`GET /v2/configuration`). `*Configured` flags
/// only say a secret exists; secret values are never read back.
struct DesktopCloudRemoteConfig: Equatable, Sendable {
    struct Model: Equatable, Sendable {
        var provider: String = ""
        var modelId: String = ""
        var baseURL: String = ""
        var keyConfigured = false
        var authMode: String = "apiKey"
        var siwcConfigured = false
    }
    struct Search: Equatable, Sendable {
        var sources: [String] = []
        var mode: String = "fallback"
        var exaKeyConfigured = false
        var braveKeyConfigured = false
    }
    var model = Model()
    var search = Search()
    /// Provider and effective endpoint reported by the running cloud model client.
    var mailModelDestination: String?
    /// Remote secret slot names the daemon reports as set (contract keys, e.g. "modelApiKey").
    var configuredSecrets: Set<String> = []
    var supportedModelProviders: [String] = []
    var supportedSearchSources: [String] = []
    /// Optimistic-lock counter (`expectedRevision` on the next write).
    var revision = 0
}

/// What the user may edit manually. Empty key fields mean "keep the stored value";
/// removing a secret is a separate explicit `deletes` action.
struct DesktopCloudConfigDraft: Equatable, Sendable {
    var modelProvider = "openai"
    var modelId = ""
    var modelBaseURL = ""
    var modelApiKey = ""
    var searchSources: [String] = []
    var searchMode = "fallback"
    var exaKey = ""
    var braveKey = ""
    var deletes: Set<String> = []
    var baseRevision = 0

    /// Conflict recovery: fields the user did not change since `base` (i.e. still equal to the
    /// snapshot the draft was built from) adopt the freshly-read remote values; edited fields
    /// stay. Returns the merged draft and the display names of fields taken from the fresh
    /// snapshot, so the UI can say exactly what moved.
    func mergedPreservingEdits(base: DesktopCloudRemoteConfig,
                               into fresh: DesktopCloudRemoteConfig) -> (draft: Self, adopted: [String]) {
        var merged = self
        var adopted: [String] = []
        // A typed key belongs to the destination shown when it was entered.
        // Keep that model section intact; otherwise a merge can send it to a different host.
        let hasModelCredentialAction = DesktopCloudSelfStore.realSecret(modelApiKey) != nil
            || deletes.contains("modelApiKey")
        if !hasModelCredentialAction, modelProvider == base.model.provider, merged.modelProvider != fresh.model.provider {
            merged.modelProvider = fresh.model.provider; adopted.append("服务商")
        }
        if !hasModelCredentialAction, modelId == base.model.modelId, merged.modelId != fresh.model.modelId {
            merged.modelId = fresh.model.modelId; adopted.append("模型标识")
        }
        if !hasModelCredentialAction, modelBaseURL == base.model.baseURL, merged.modelBaseURL != fresh.model.baseURL {
            merged.modelBaseURL = fresh.model.baseURL; adopted.append("接口地址")
        }
        if searchSources == base.search.sources, merged.searchSources != fresh.search.sources {
            merged.searchSources = fresh.search.sources; adopted.append("搜索来源")
        }
        if searchMode == base.search.mode, merged.searchMode != fresh.search.mode {
            merged.searchMode = fresh.search.mode; adopted.append("执行方式")
        }
        merged.baseRevision = fresh.revision
        return (merged, adopted)
    }
}

/// One apply call: non-secret fields plus the plaintext secrets the user chose to upload.
/// `includes*` decide whether the whole `configuration.model`/`configuration.search` objects go
/// in the envelope — the contract treats omitted objects as "keep current" (contract key names:
/// modelApiKey/exaApiKey/braveApiKey). Secrets exist only in memory and are sealed into the JWE.
struct DesktopCloudConfigApply: Equatable, Sendable {
    var config: DesktopCloudConfigDraft
    var includesModel = false
    var includesSearch = false
    var secrets: [String: String] = [:]
}

/// Result of one apply: the POST receipt confirms the write regardless of the follow-up read.
/// `config` is nil only when the receipt was accepted but the refresh GET failed — the apply
/// still took effect; the caller reports read-back failure separately from submit failure.
struct DesktopCloudApplyOutcome: Equatable, Sendable {
    var config: DesktopCloudRemoteConfig?
    /// Server-assigned revision of this write, from the receipt.
    var revision: Int
    var refreshed: Bool
}

/// The cloud configuration transport (`/v2/configuration`, JWE-sealed applies).
/// `DesktopCloudClientConfigSync` in production, a fake in tests. Secrets never appear in fetch results.
protocol DesktopCloudConfigSync: Sendable {
    func fetchConfig() async throws -> DesktopCloudRemoteConfig
    func applyConfig(_ request: DesktopCloudConfigApply, requestId: String) async throws -> DesktopCloudApplyOutcome
}

// MARK: - Local import catalog

/// What the Mac can offer the cloud, built from the real settings stores. No secret values are
/// loaded here — `hasAPIKey` only checks presence; values are read at confirm time.
struct DesktopCloudImportCatalog: Equatable, Sendable {
    struct ProviderItem: Equatable, Identifiable, Sendable {
        var id: UUID
        var name: String
        var kindTitle: String
        var baseURL: String
        var modelDisplay: String
        var hasAPIKey: Bool
        /// apiKey / plan providers can export a key; OAuth login state is device-bound and is not offered.
        var exportable: Bool
        /// The mapped cloud protocol is in the daemon's supported set (gemini is not).
        var supported: Bool
        /// True for the provider this Mac currently runs on — the import sheet preselects it.
        var selectedLocally: Bool
        var note: String?
        /// What the import UI may offer/select: a key-bearing local credential on a supported protocol.
        var selectable: Bool { exportable && supported }
    }
    struct SearchItem: Equatable, Identifiable, Sendable {
        var id: DesktopSearchService
        var title: String
        /// Cloud source names this local service maps to (free aggregates bing + duckduckgo).
        var cloudSources: [String]
        /// Remote secret slot fed by this service's key (contract credential names), if any.
        var secretKey: String?
        var hasAPIKey: Bool
        var supported: Bool
        var enabledLocally: Bool
    }
    var providers: [ProviderItem]
    var search: [SearchItem]
    var executionMode: DesktopSearchExecutionMode
    var resultCount: Int

    static let freeCloudSources = ["bing", "duckduckgo"]

    /// Local service → cloud sources; nil when the cloud has no such source.
    static func cloudSources(for service: DesktopSearchService) -> [String]? {
        switch service {
        case .free: freeCloudSources
        case .exa: ["exa"]
        case .brave: ["brave"]
        default: nil
        }
    }
}

/// The user's choices in the import sheet: one provider for the single cloud model slot,
/// plus any subset of cloud-supported search sources.
struct DesktopCloudImportPlan: Equatable, Sendable {
    var providerID: UUID?
    var searchServices: Set<DesktopSearchService> = []
    var searchMode: DesktopSearchExecutionMode = .sequentialFallback
    var deletes: Set<String> = []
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
    static let deviceName = Host.current().localizedName ?? "Mac"

    private(set) var connection: DesktopCloudConnection?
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
    private(set) var isRefreshingRelay = false
    private(set) var relayError: String?
    var pairedDevicesCapabilities: [DesktopCloudClient.PairedDeviceCapabilitiesSnapshot] = []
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
    @ObservationIgnored var activeConversationHandoffProvider: (@MainActor () -> HandoffCreateRequest?)? = nil
    @ObservationIgnored var activeConversationFullHandoffProvider: (@MainActor (_ targetDeviceId: String?, _ pendingTask: String?, _ conversationId: String?) async -> CrossDeviceHandoffCreateRequest?)? = nil
    /// P0 Cross-Device Unified Contract state (404 degradation, inbox polling, recent activities, card insertion).
    var cloudFeatureAvailability = CrossDeviceCloudFeatureAvailability()
    var unifiedIncomingHandoffs: [DesktopUnifiedHandoffItem] = []
    var recentCallReceipts: [CrossDeviceInboxCallReceipt] = []
    @ObservationIgnored var lastCrossDeviceInboxCursorMs: Int64 = 0
    @ObservationIgnored var crossDeviceInboxPollingTask: Task<Void, Never>?
    @ObservationIgnored var crossDeviceInboxPollInFlight = false
    @ObservationIgnored weak var localDialogueCoordinator: DesktopMacDialogueCoordinator?
    @ObservationIgnored private var delegatedResultsPollInFlight = false

    @ObservationIgnored var activeCrossDeviceCardInserter: (@MainActor (CrossDeviceCard, String?) async -> Bool)? = nil
    @ObservationIgnored var activeCrossDeviceCardStatusUpdater: (@MainActor (String, CrossDeviceCard.Status) async -> Void)? = nil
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
    @ObservationIgnored var activeReturnResultHandoffHandler: (@MainActor (DesktopUnifiedHandoffItem) async -> Bool)? = nil
    @ObservationIgnored var activeOrchestrationsByConversation: [String: DesktopOrchestrationCard] = [:]
    @ObservationIgnored var localScreenRecorder: DesktopScreenRecorder = DesktopScreenRecorder()
    @ObservationIgnored var activeCloudToken: String? = nil
    var pendingPairing: DesktopCloudPairingPayload?
    var notice: Notice?

    let deviceToolConsent: DesktopDeviceToolConsentStore
    private(set) var deviceToolLoop: DesktopCloudDeviceToolLoop?
    @ObservationIgnored private var client: DesktopCloudClient?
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
    var isMemorySyncEnabled: Bool { memoryCoordinator?.isMemorySyncEnabled ?? true }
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
        executor.uploadScreen = { [weak self] targetDeviceId, data in
            guard let client = self?.activeCloudClient else { throw DesktopCloudError.invalidResponse }
            let item = try await client.createRelayItem(.init(kind: "image", targetDeviceId: targetDeviceId,
                targetPlatform: nil, mimeType: "image/jpeg", filename: "mac-screen.jpg", text: nil,
                dataBase64: data.base64EncodedString(), ttlSeconds: 900))
            return item.id
        }
        executor.uploadRelayMedia = { [weak self] targetDeviceId, kind, mimeType, filename, data in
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
            ))
            return item.id
        }
        if let data = defaults.data(forKey: Self.connectionKey),
           let saved = try? JSONDecoder().decode(DesktopCloudConnection.self, from: data),
           let token = tokens.load(key: Self.tokenKey) {
            connection = saved
            install(saved, token: token)
        }
    }

    private func install(_ connection: DesktopCloudConnection, token: String) {
        let client = DesktopCloudClient(addrs: connection.addrs, port: connection.port,
                                        fingerprint: connection.fingerprint, token: token)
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
        dialogue.onRevoked = { [weak self] in _ = self?.handleWave2Error(DesktopCloudError.unauthorized, for: client) }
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
        heartbeatError = nil
        isUpdatingHeartbeat = false
        self.client = client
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
        if autoStartDeviceToolLoop, let transport = makeDeviceToolTransport(client, connection) {
            deviceToolLoop?.attach(transport: transport)
            startPhase2Services(connection: connection, token: token)
        }
    }

    // MARK: - Pairing

    /// Deep link or paste entry. Pairing still needs an explicit fingerprint confirmation.
    func receivePairingLink(_ link: String) {
        guard let payload = DesktopCloudPairingPayload.parse(link) else {
            notice = Notice(text: "配对链接无效，请在云端重新运行 amber-cli pair", isError: true)
            return
        }
        pendingPairing = payload
        notice = nil
    }

    func pasteLinkFromClipboard() {
        receivePairingLink(NSPasteboard.general.string(forType: .string) ?? "")
    }

    func confirmPairing() async {
        guard let payload = pendingPairing, !isBusy else { return }
        isBusy = true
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
            let saved = DesktopCloudConnection(gatewayId: response.gatewayId, name: response.gatewayName,
                addrs: payload.addrs, port: payload.port, fingerprint: payload.fp, deviceId: response.deviceId)
            if let importKey { pins.pin(importKey.kid, forGateway: saved.gatewayId) }
            defaults.set(try? JSONEncoder().encode(saved), forKey: Self.connectionKey)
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
            await refresh()
        } catch {
            notice = Notice(text: error.localizedDescription, isError: true)
        }
    }

    func unpair() async {
        guard !isBusy else { return }
        isBusy = true
        defer { isBusy = false }
        // Best effort: if the cloud is unreachable the device stays listed there until revoked server-side.
        // 401 means the cloud already dropped this device, which is the outcome we wanted.
        var reached = true
        do {
            try await client?.unpair()
        } catch DesktopCloudError.unauthorized {
        } catch {
            reached = false
        }
        forget()
        notice = reached ? nil : Notice(text: "已在本机取消配对。云端当前不可达，可在云端用 amber-cli devices 核对后再吊销此设备", isError: false)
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
            await memoryCoordinator?.syncMemory(trigger: .statusHint, remoteRevHint: latest.memoryRev)
            await deviceToolLoop?.announceCapabilities()
            await refreshRemoteConfig()
            await refreshRules()
            await refreshProactiveSummary()
            await refreshPendingCrossDeviceApprovals()
            await refreshIncomingHandoffs()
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

    func refreshProactiveSummary() async {
        guard let client else { return }
        do {
            let summary = try await client.fetchProactiveSummary()
            guard self.client === client else { return }
            proactiveSummary = summary
            heartbeatError = nil
        } catch is CancellationError {
        } catch {
            guard self.client === client else { return }
            if !forgetIfRevoked(error) { heartbeatError = error.localizedDescription }
        }
    }

    func updateHeartbeat(
        intervalMinutes: Int? = nil,
        maxDigsPerDay: Int? = nil,
        maxTokensPerDay: Int? = nil,
        maxDeliveriesPerDay: Int? = nil,
        autoReactionsEnabled: Bool? = nil
    ) async {
        guard let client else { return }
        var body: [String: Any] = [:]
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

    func refreshRelayInbox(targetSelf: Bool = true) async {
        guard let client, !isRefreshingRelay else { return }
        isRefreshingRelay = true
        defer { if self.client === client { isRefreshingRelay = false } }
        do {
            let response = try await client.listRelayItems(since: 0, targetSelf: targetSelf)
            guard self.client === client else { return }
            relayInboxItems = response.items
            relayError = nil
        } catch {
            guard self.client === client, !forgetIfRevoked(error) else { return }
            relayError = error.localizedDescription
        }
    }

    func refreshPairedDevicesCapabilities() async {
        guard let client else { return }
        do {
            let list = try await client.fetchDeviceCapabilities()
            guard self.client === client else { return }
            pairedDevicesCapabilities = list
        } catch {
            guard self.client === client else { return }
            _ = forgetIfRevoked(error)
        }
    }

    func sendClipboardToRelay(targetPlatform: String? = nil, targetDeviceId: String? = nil) async {
        guard let client else {
            notice = Notice(text: "请先完成云端配对。", isError: true)
            return
        }
        let text = NSPasteboard.general.string(forType: .string) ?? ""
        guard !text.isEmpty else {
            notice = Notice(text: "当前剪贴板里没有可发送的文本。", isError: true)
            return
        }
        do {
            let meta = try await client.createRelayItem(
                RelayItemCreateRequest(
                    kind: "clipboard",
                    targetDeviceId: targetDeviceId,
                    targetPlatform: targetPlatform,
                    mimeType: "text/plain",
                    text: text,
                    ttlSeconds: RelayStore.defaultTTLSeconds
                )
            )
            guard self.client === client else { return }
            notice = Notice(text: "已发送到跨端接力（\(meta.byteSize) 字节，15 分钟内有效）", isError: false)
            await refreshRelayInbox(targetSelf: false)
        } catch {
            guard self.client === client, !forgetIfRevoked(error) else { return }
            notice = Notice(text: "跨端接力发送失败：\(error.localizedDescription)", isError: true)
        }
    }

    func receiveRelayItemToClipboard(id: String) async {
        guard let client else { return }
        do {
            let full = try await client.getRelayItem(id: id)
            guard self.client === client else { return }
            if let text = full.text, full.dataBase64 == nil || full.kind == "clipboard" {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
                notice = Notice(text: "已复制到这台 Mac 的剪贴板。", isError: false)
            } else if let b64 = full.dataBase64, let data = Data(base64Encoded: b64), data.count <= RelayStore.maxItemBytes {
                let name = full.filename?.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last.map(String.init)
                let filename = name.flatMap { $0 == "." || $0 == ".." || $0.utf8.contains(0) ? nil : $0 } ?? "amber-drop"
                let dir = FileManager.default.temporaryDirectory
                    .appendingPathComponent("AmberDrop", isDirectory: true)
                    .appendingPathComponent(UUID().uuidString, isDirectory: true)
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                let fileURL = dir.appendingPathComponent(filename)
                try data.write(to: fileURL, options: .atomic)
                notice = Notice(text: "已接收文件到临时目录：\(fileURL.lastPathComponent)", isError: false)
            } else {
                throw DesktopCloudError.invalidResponse
            }
        } catch {
            guard self.client === client, !forgetIfRevoked(error) else { return }
            notice = Notice(text: "接收接力内容失败：\(error.localizedDescription)", isError: true)
        }
    }

    func deleteRelayItem(id: String) async {
        guard let client else { return }
        do {
            _ = try await client.deleteRelayItem(id: id)
            guard self.client === client else { return }
            relayInboxItems.removeAll { $0.id == id }
        } catch {
            guard self.client === client, !forgetIfRevoked(error) else { return }
            relayError = error.localizedDescription
        }
    }

    func executeRelayAgentTool(
        name: String,
        argumentsJSON: String,
        conversationId: String? = nil,
        cardInserter: (@MainActor (CrossDeviceCard, String?) async -> Bool)? = nil,
        handoffProvider: (@MainActor (_ targetDeviceId: String?, _ pendingTask: String?) async -> CrossDeviceHandoffCreateRequest?)? = nil,
        delegateExecutor: (@MainActor (_ target: String, _ task: String, _ conversationId: String?) async -> Result<(status: CrossDeviceCard.Status, summary: String, detailText: String, attachments: [CrossDeviceCardAttachment]), Error>)? = nil
    ) async -> String {
        let args = (try? JSONSerialization.jsonObject(with: Data(argumentsJSON.utf8)) as? [String: Any]) ?? [:]
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes, .sortedKeys]
        let resolvedInserter = cardInserter ?? activeCrossDeviceCardInserter
        func encodeResult(_ object: [String: Any]) -> String {
            guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
                  let str = String(data: data, encoding: .utf8) else {
                return #"{"ok":false,"error":"encode_failed"}"#
            }
            return str
        }
        do {
            switch name {
            case CrossDeviceToolNames.deviceList:
                guard let client else {
                    return encodeResult(["ok": false, "error": "cloud_not_paired", "message": "当前尚未连接 Amber 云端，无法获取设备列表。"])
                }
                let snapshots = try await client.fetchDeviceCapabilities()
                pairedDevicesCapabilities = snapshots
                let entries: [DesktopDeviceListEntryWithSpecs] = snapshots.map { item in
                    DesktopDeviceListEntryWithSpecs(
                        deviceId: item.deviceId,
                        name: item.deviceName,
                        platform: item.platform,
                        online: item.live,
                        lastActiveAt: item.updatedAtMs,
                        capabilities: item.tools,
                        toolSpecs: item.toolSpecs,
                        lanAccel: item.lanAccel
                    )
                }.sorted { lhs, rhs in
                    if lhs.online != rhs.online { return lhs.online && !rhs.online }
                    return lhs.lastActiveAt > rhs.lastActiveAt
                }
                guard let data = try? encoder.encode(entries), let text = String(data: data, encoding: .utf8) else {
                    return "[]"
                }
                return text

            case CrossDeviceToolNames.deviceCall:
                guard let deviceId = (args["deviceId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !deviceId.isEmpty,
                      let tool = (args["tool"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !tool.isEmpty else {
                    return encodeResult(["callId": "", "status": "failed", "result": NSNull(), "error": ["code": "invalid_args", "message": "请选择要调用的设备和能力"]])
                }
                let rawArgs = (args["arguments"] as? [String: Any]) ?? [:]
                let jsonArgs = rawArgs.mapValues(CrossDeviceJSONValue.fromAny)
                let orchId = (args["orchestrationId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                let orchTitle = (args["orchestrationTitle"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                let stepTitle = (args["stepTitle"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                let targetName = pairedDevicesCapabilities.first(where: { $0.deviceId == deviceId })?.deviceName ?? "其他设备"

                let stepHandle = await beginLocalOrchestrationStep(
                    conversationId: conversationId,
                    orchestrationId: orchId,
                    orchestrationTitle: orchTitle,
                    stepTitle: stepTitle,
                    targetDeviceId: deviceId,
                    targetDeviceName: targetName,
                    tool: tool
                )

                let result = await invokeRemoteDeviceCall(
                    deviceId: deviceId,
                    tool: tool,
                    arguments: jsonArgs,
                    waitSeconds: 20,
                    conversationId: conversationId
                )
                switch result {
                case .success(let callResponse):
                    await finishLocalOrchestrationStep(
                        handle: stepHandle,
                        response: callResponse,
                        errorMessage: callResponse.error?.message
                    )
                    let receiver = connection?.deviceId
                    let screenshotClient = activeCloudClient
                    let output = await CrossDeviceScreenRelay.materializeToolScreenshot(
                        callResponse, tool: tool, defaults: defaults, deviceId: receiver,
                        fetch: { id in
                            guard let full = try? await screenshotClient?.getRelayItem(id: id),
                                  full.id == id, full.sourceDeviceId == deviceId,
                                  receiver == nil || full.targetDeviceId == nil || full.targetDeviceId == receiver,
                                  let base64 = full.dataBase64, !Task.isCancelled else { return nil }
                            return (base64, full.mimeType, full.filename)
                        },
                        persist: { Self.persistCrossDeviceMedia(data: $0, mimeType: $1, preferredName: $2) }
                    )
                    guard let data = try? encoder.encode(output), let text = String(data: data, encoding: .utf8) else {
                        return encodeResult(["callId": callResponse.callId, "status": callResponse.status])
                    }
                    return text
                case .failure(DesktopCloudError.notFound):
                    await finishLocalOrchestrationStep(
                        handle: stepHandle,
                        response: nil,
                        errorMessage: "当前云端版本暂不支持直接调用其他设备"
                    )
                    return encodeResult(["callId": "", "status": "failed", "result": NSNull(), "error": ["code": "unsupported", "message": "当前云端版本暂不支持直接调用其他设备"]])
                case .failure:
                    let message = "暂时无法联系目标设备，请重试"
                    await finishLocalOrchestrationStep(
                        handle: stepHandle,
                        response: nil,
                        errorMessage: message
                    )
                    return encodeResult(["callId": "", "status": "failed", "result": NSNull(), "error": ["code": "call_failed", "message": message]])
                }

            case DesktopCrossDevicePhase2ToolNames.deviceScreenRecord:
                return await executeDeviceScreenRecordTool(
                    args: args,
                    conversationId: conversationId,
                    encodeResult: encodeResult
                )

            case CrossDeviceToolNames.deviceScreenSnapshot:
                let requested = (args["deviceId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                let normalizedDeviceId = (requested?.isEmpty == false) ? requested : nil
                guard let normalizedDeviceId else {
                    return encodeResult(["ok": false, "error": "screen_unavailable", "message": "此设备没有虚拟屏，请指定要查看的设备"])
                }
                let snapResult = await requestRemoteScreenSnapshot(deviceId: normalizedDeviceId)
                switch snapResult {
                case .success(let snap):
                    var output: [String: Any] = [
                        "ok": true, "deviceId": snap.deviceId, "deviceName": snap.deviceName,
                        "mimeType": snap.mimeType, "imageRef": snap.savedPath, "sizeBytes": snap.imageData.count
                    ]
                    if let relayId = snap.relayId {
                        output["relayId"] = relayId
                        output["duplicateScreenshotPreview"] = CrossDeviceInboxCardHistory.recordScreenRelay(
                            relayId, defaults: defaults, deviceId: connection?.deviceId, includesPreview: true
                        )
                    }
                    return encodeResult(output)
                case .failure(DesktopCloudError.notFound):
                    return encodeResult(["ok": false, "error": "unsupported", "message": "当前云端版本暂不支持远程看屏"])
                case .failure(let err):
                    return encodeResult(["ok": false, "error": "screen_failed", "message": err.localizedDescription])
                }

            case CrossDeviceToolNames.deviceSendFile:
                guard let client else {
                    return encodeResult(["ok": false, "error": "cloud_not_paired", "message": "当前尚未连接 Amber 云端，无法发送文件。"])
                }
                guard let deviceId = (args["deviceId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !deviceId.isEmpty else {
                    return encodeResult(["ok": false, "error": "invalid_args", "message": "缺少目标设备 deviceId"])
                }
                let path = (args["path"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                let attachmentId = (args["attachmentId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                let fileData: Data
                let fileName: String
                let mimeType: String
                let localPath: String?
                if let path, !path.isEmpty {
                    let expanded = (path as NSString).expandingTildeInPath
                    let url = URL(fileURLWithPath: expanded)
                    let fileSize = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
                    guard fileSize > 0 else {
                        return encodeResult(["ok": false, "error": "file_not_found", "message": "找不到要发送的文件：\(url.lastPathComponent)"])
                    }
                    let resolvedFileName = url.lastPathComponent
                    let resolvedMimeType = Self.mimeTypeForFilename(resolvedFileName)
                    // §3.3: Try LAN direct acceleration first (especially for > 8 MiB files); fallback to cloud for <= 8 MiB.
                    if let lanTicketId = await tryLanUploadFile(
                        fileURL: url,
                        targetDeviceId: deviceId,
                        filename: resolvedFileName,
                        mimeType: resolvedMimeType,
                        sizeBytes: fileSize
                    ) {
                        let targetName = pairedDevicesCapabilities.first(where: { $0.deviceId == deviceId })?.deviceName ?? "目标设备"
                        let card = CrossDeviceCard(
                            kind: .file,
                            cardId: "file:lan:\(lanTicketId)",
                            sourceDeviceId: deviceId,
                            sourceDeviceName: targetName,
                            title: resolvedFileName,
                            status: .done,
                            createdAt: Int64(Date().timeIntervalSince1970 * 1_000),
                            payload: CrossDeviceCardPayload(
                                name: resolvedFileName,
                                mimeType: resolvedMimeType,
                                sizeBytes: fileSize,
                                localPath: expanded
                            )
                        )
                        _ = await resolvedInserter?(card, conversationId)
                        return encodeResult(["ok": true, "lanTicketId": lanTicketId, "transport": "lan"])
                    }
                    guard fileSize <= Int64(RelayStore.maxItemBytes) else {
                        return encodeResult(["ok": false, "error": "file_too_large", "message": "文件超过 8 MB，请在与目标设备处于同一局域网时重试"])
                    }
                    guard let loaded = try? Data(contentsOf: url), !loaded.isEmpty else {
                        return encodeResult(["ok": false, "error": "file_not_found", "message": "找不到要发送的文件：\(url.lastPathComponent)"])
                    }
                    fileData = loaded
                    fileName = resolvedFileName
                    mimeType = resolvedMimeType
                    localPath = expanded
                } else if let attachmentId, !attachmentId.isEmpty {
                    let existing = try await client.getRelayItem(id: attachmentId)
                    guard let b64 = existing.dataBase64, let loaded = Data(base64Encoded: b64), !loaded.isEmpty else {
                        return encodeResult(["ok": false, "error": "attachment_not_found", "message": "找不到对应附件"])
                    }
                    fileData = loaded
                    fileName = existing.filename ?? "attachment"
                    mimeType = existing.mimeType
                    localPath = Self.persistCrossDeviceMedia(data: loaded, mimeType: mimeType, preferredName: fileName)
                } else {
                    return encodeResult(["ok": false, "error": "invalid_args", "message": "请提供 path 或 attachmentId"])
                }
                let kind = mimeType.lowercased().hasPrefix("image/") ? "image" : "file"
                let meta = try await client.createRelayItem(
                    RelayItemCreateRequest(
                        kind: kind,
                        targetDeviceId: deviceId,
                        mimeType: mimeType,
                        filename: fileName,
                        dataBase64: fileData.base64EncodedString(),
                        ttlSeconds: RelayStore.defaultTTLSeconds
                    )
                )
                let targetName = pairedDevicesCapabilities.first(where: { $0.deviceId == deviceId })?.deviceName ?? "目标设备"
                let card = CrossDeviceCard(
                    kind: .file,
                    cardId: "file:out:\(meta.id)",
                    sourceDeviceId: deviceId,
                    sourceDeviceName: targetName,
                    title: fileName,
                    status: .done,
                    createdAt: meta.createdAtMs,
                    payload: CrossDeviceCardPayload(
                        name: fileName,
                        mimeType: mimeType,
                        sizeBytes: Int64(fileData.count),
                        relayId: meta.id,
                        localPath: localPath
                    )
                )
                _ = await resolvedInserter?(card, conversationId)
                return encodeResult(["relayId": meta.id])

            case CrossDeviceToolNames.handoffToDevice:
                let rawKind = (args["kind"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                let handoffKind: DesktopHandoffKind = rawKind == DesktopHandoffKind.returnResult.rawValue ? .returnResult : .continue
                var rawDeviceId = (args["deviceId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                var targetConversationId = (args["targetConversationId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                if handoffKind == .returnResult,
                   let convHex = conversationId,
                   let convUUID = UUID(uuidString: convHex),
                   let pointer = DesktopHandoffSourcePointer.pointer(for: convUUID, defaults: defaults) {
                    if rawDeviceId?.isEmpty != false { rawDeviceId = pointer.sourceDeviceId }
                    if targetConversationId?.isEmpty != false { targetConversationId = pointer.sourceConversationId }
                }
                if handoffKind == .continue, rawDeviceId?.isEmpty != false {
                    let otherOnline = pairedDevicesCapabilities.filter { $0.live && $0.deviceId != connection?.deviceId }
                    if otherOnline.count == 1 { rawDeviceId = otherOnline[0].deviceId }
                }
                let targetDeviceId = (rawDeviceId?.isEmpty == false) ? rawDeviceId : nil
                let resolvedTargetConvId = (targetConversationId?.isEmpty == false) ? targetConversationId : nil
                let rawPending = (args["pendingTask"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                let pendingTask = (rawPending?.isEmpty == false) ? rawPending : nil
                let baseRequest = if let handoffProvider {
                    await handoffProvider(targetDeviceId, pendingTask)
                } else {
                    await activeConversationFullHandoffProvider?(targetDeviceId, pendingTask, conversationId)
                }
                guard let baseRequest else {
                    return encodeResult(["ok": false, "error": "handoff_failed", "message": "暂时无法准备对话接力内容，请重试"])
                }
                let phase2Req = DesktopPhase2HandoffCreateRequest(
                    from: baseRequest,
                    kind: handoffKind,
                    targetConversationId: resolvedTargetConvId
                )
                guard let created = await createPhase2ConversationHandoff(phase2Req) else {
                    return encodeResult(["ok": false, "error": "handoff_failed", "message": "暂时无法发起对话接力，请确认已连接 Amber 云端"])
                }
                let targetName = targetDeviceId.flatMap { id in
                    pairedDevicesCapabilities.first(where: { $0.deviceId == id })?.deviceName
                } ?? "其他设备"
                let card = CrossDeviceCard(
                    kind: .handoff,
                    cardId: "handoff:out:\(created.id)",
                    sourceDeviceId: targetDeviceId ?? "",
                    sourceDeviceName: targetName,
                    title: handoffKind == .returnResult ? "已将结果带回 \(targetName)" : baseRequest.title,
                    status: .done,
                    createdAt: created.createdAtMs,
                    payload: CrossDeviceCardPayload(
                        summary: baseRequest.summary,
                        handoffId: created.id,
                        direction: "out",
                        messageCount: baseRequest.messages.count,
                        pendingTask: baseRequest.pendingTask
                    )
                )
                _ = await resolvedInserter?(card, conversationId)
                return encodeResult(["handoffId": created.id, "kind": handoffKind.rawValue])

            case CrossDeviceToolNames.delegateTo:
                guard let rawTarget = (args["target"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                      rawTarget == "mac" || rawTarget == "cloud",
                      let task = (args["task"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !task.isEmpty else {
                    return encodeResult(["ok": false, "error": "invalid_args", "message": "请提供 target（mac 或 cloud）和 task"])
                }
                let targetLabel = rawTarget == "mac" ? "Mac" : "云端"
                guard let conversationId, !conversationId.isEmpty else {
                    return encodeResult(["ok": false, "error": "missing_conversation", "message": "请先打开一个对话再委派任务"])
                }
                let requestId = UUID().uuidString.lowercased()
                let execOutcome: Result<(status: CrossDeviceCard.Status, summary: String, detailText: String, attachments: [CrossDeviceCardAttachment]), Error>
                if let delegateExecutor {
                    execOutcome = await delegateExecutor(rawTarget, task, conversationId)
                } else {
                    execOutcome = await submitDelegatedTask(target: rawTarget, task: task,
                        conversationId: conversationId, requestId: requestId)
                }
                switch execOutcome {
                case .success(let outcome):
                    let card = CrossDeviceCard(
                        kind: .result,
                        cardId: "result:\(rawTarget):\(requestId)",
                        sourceDeviceId: rawTarget,
                        sourceDeviceName: targetLabel,
                        title: String(task.prefix(60)),
                        status: outcome.status,
                        createdAt: Int64(Date().timeIntervalSince1970 * 1_000),
                        payload: CrossDeviceCardPayload(
                            targetLabel: targetLabel,
                            summary: outcome.summary,
                            detailText: outcome.detailText,
                            attachments: outcome.attachments.isEmpty ? nil : outcome.attachments
                        )
                    )
                    _ = await resolvedInserter?(card, conversationId)
                    return encodeResult([
                        "ok": outcome.status != .failed,
                        "target": rawTarget,
                        "status": outcome.status.rawValue,
                        "summary": outcome.summary,
                        "detailText": outcome.detailText,
                        "workItemId": "",
                        "cardId": card.cardId
                    ])
                case .failure(let err):
                    return encodeResult(["ok": false, "error": "delegate_failed", "message": err.localizedDescription])
                }

            case CrossDeviceToolNames.relaySendToDevice:
                guard let client else {
                    return encodeResult(["ok": false, "error": "cloud_not_paired", "message": "当前未配对云端，无法使用跨端快传。"])
                }
                if let path = (args["path"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !path.isEmpty,
                   let targetId = (args["deviceId"] as? String) ?? (args["targetDeviceId"] as? String),
                   !targetId.isEmpty {
                    let aliased = encodeResult(["deviceId": targetId, "path": path])
                    return await executeRelayAgentTool(
                        name: CrossDeviceToolNames.deviceSendFile,
                        argumentsJSON: aliased,
                        conversationId: conversationId,
                        cardInserter: resolvedInserter
                    )
                }
                let kind = ((args["kind"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()).flatMap { $0.isEmpty ? nil : $0 } ?? "clipboard"
                let mimeType = ((args["mimeType"] as? String) ?? (args["mime_type"] as? String))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "text/plain"
                let text = args["text"] as? String
                let dataBase64 = (args["dataBase64"] as? String) ?? (args["data_base_64"] as? String) ?? (args["data_base64"] as? String)
                let targetDeviceId = (args["deviceId"] as? String) ?? (args["targetDeviceId"] as? String) ?? (args["target_device_id"] as? String)
                let targetPlatform = (args["targetPlatform"] as? String) ?? (args["target_platform"] as? String)
                let filename = args["filename"] as? String
                let ttlSeconds = (args["ttlSeconds"] as? Int) ?? (args["ttl_seconds"] as? Int)
                let meta = try await client.createRelayItem(
                    RelayItemCreateRequest(
                        kind: kind,
                        targetDeviceId: targetDeviceId,
                        targetPlatform: targetPlatform,
                        mimeType: mimeType,
                        filename: filename,
                        text: text,
                        dataBase64: dataBase64,
                        ttlSeconds: ttlSeconds
                    )
                )
                let metaData = try encoder.encode(meta)
                let metaObj = (try? JSONSerialization.jsonObject(with: metaData)) ?? [:]
                return encodeResult(["ok": true, "relayId": meta.id, "item": metaObj])

            case CrossDeviceToolNames.relayListInbox:
                guard let client else {
                    return encodeResult(["ok": false, "error": "cloud_not_paired", "message": "当前未配对云端，无法查看收件箱。"])
                }
                let since = (args["since"] as? NSNumber)?.int64Value ?? 0
                let targetSelf = (args["targetSelf"] as? Bool) ?? (args["target_self"] as? Bool) ?? true
                let list = try await client.listRelayItems(since: since, targetSelf: targetSelf)
                let listData = try encoder.encode(list)
                let listObj = (try? JSONSerialization.jsonObject(with: listData)) ?? [:]
                return encodeResult(["ok": true, "inbox": listObj])

            case CrossDeviceToolNames.relayReceiveItem:
                // §3: NEVER put raw dataBase64 into model context! Persist locally and insert a crossDeviceCard.
                guard let client else {
                    return encodeResult(["ok": false, "error": "cloud_not_paired", "message": "当前未配对云端，无法接收内容。"])
                }
                guard let id = (args["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty else {
                    return encodeResult(["ok": false, "error": "invalid_args", "message": "缺少接力条目 id"])
                }
                let full = try await client.getRelayItem(id: id)
                if (args["copyToClipboard"] as? Bool) == true, let text = full.text, !text.isEmpty {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                }
                let isImage = full.kind == "image" || full.mimeType.lowercased().hasPrefix("image/")
                let receivingDevice = connection?.deviceId
                let history = receivingDevice.map {
                    CrossDeviceInboxCardHistory.load(defaults: defaults, deviceId: $0, now: Int64(Date().timeIntervalSince1970 * 1_000))
                } ?? [:]
                let isCapture = CrossDeviceScreenRelay.isCapture(id: full.id, mimeType: full.mimeType, filename: full.filename,
                                                                 textPreview: full.textPreview, history: history)
                var savedLocalPath: String? = nil
                var duplicatePreview = false
                let binary = full.dataBase64.flatMap { Data(base64Encoded: $0) }
                    ?? (full.kind == "file" ? full.text.map { Data($0.utf8) } : nil)
                if let decoded = binary, !decoded.isEmpty {
                    let preferredName = full.filename ?? (isImage ? "relay-image-\(full.id.prefix(8))" : "relay-file-\(full.id.prefix(8))")
                    savedLocalPath = Self.persistCrossDeviceMedia(data: decoded, mimeType: full.mimeType, preferredName: preferredName)
                    if isCapture {
                        duplicatePreview = CrossDeviceInboxCardHistory.recordScreenRelay(
                            full.id, defaults: defaults, deviceId: receivingDevice, expiresAt: full.expiresAtMs,
                            includesPreview: isImage && savedLocalPath?.isEmpty == false
                        )
                    } else if let resolvedInserter {
                        let card = CrossDeviceCard(
                            kind: .file,
                            cardId: "file:in:\(full.id)",
                            sourceDeviceId: full.sourceDeviceId,
                            sourceDeviceName: full.sourceDeviceName,
                            title: full.filename ?? "跨设备文件",
                            status: .done,
                            createdAt: full.createdAtMs,
                            payload: CrossDeviceCardPayload(
                                name: full.filename ?? "未命名文件",
                                mimeType: full.mimeType,
                                sizeBytes: full.byteSize,
                                relayId: full.id,
                                localPath: savedLocalPath
                            )
                        )
                        if await resolvedInserter(card, conversationId) {
                            CrossDeviceInboxCardHistory.recordRelayCard(
                                full.id, defaults: defaults, deviceId: receivingDevice, expiresAt: full.expiresAtMs
                            )
                        }
                    }
                }
                if full.kind == "file", !isImage {
                    return encodeResult(["ok": true, "item": [
                        "filename": full.filename ?? "未命名文件",
                        "summary": full.textPreview ?? "原始文件已保存到对话卡片"
                    ]])
                }
                var safeItem: [String: Any] = [
                    "id": full.id,
                    "kind": full.kind,
                    "sourceDeviceId": full.sourceDeviceId,
                    "sourceDeviceName": full.sourceDeviceName,
                    "sourcePlatform": full.sourcePlatform,
                    "mimeType": full.mimeType,
                    "byteSize": full.byteSize,
                    "createdAtMs": full.createdAtMs
                ]
                if let filename = full.filename { safeItem["filename"] = filename }
                if isCapture {
                    safeItem["processScreenshot"] = true
                    safeItem["duplicateScreenshotPreview"] = duplicatePreview
                }
                if let textPreview = full.textPreview { safeItem["summary"] = textPreview }
                if let text = full.text, !text.isEmpty, full.kind == "clipboard" || full.dataBase64 == nil {
                    safeItem["text"] = String(text.prefix(8_000))
                }
                if let savedLocalPath {
                    safeItem["localPath"] = savedLocalPath
                    if isImage { safeItem["imageRef"] = savedLocalPath }
                }
                return encodeResult(["ok": true, "item": safeItem])

            default:
                return encodeResult(["ok": false, "error": "unsupported_tool"])
            }
        } catch {
            return encodeResult(["ok": false, "error": "cross_device_failed", "message": error.localizedDescription])
        }
    }

    private struct PendingDelegation: Codable {
        var requestId: String
        var conversationId: String
        var target: String
        var title: String
        var workItemIds: [String]
        var cursor: Int64 = 0
    }

    private var pendingDelegationsKey: String {
        "crossDevice.desktopDelegations.\(connection?.deviceId ?? "local")"
    }

    private func pendingDelegations(key: String) -> [String: PendingDelegation] {
        defaults.data(forKey: key).flatMap { try? JSONDecoder().decode([String: PendingDelegation].self, from: $0) } ?? [:]
    }

    private func storeDelegation(_ value: PendingDelegation?, requestId: String, key: String) {
        var pending = pendingDelegations(key: key)
        pending[requestId] = value
        defaults.set(try? JSONEncoder().encode(pending), forKey: key)
    }

    private func submitDelegatedTask(target: String, task: String, conversationId: String, requestId: String)
        async -> Result<(status: CrossDeviceCard.Status, summary: String, detailText: String, attachments: [CrossDeviceCardAttachment]), Error> {
        let key = pendingDelegationsKey
        do {
            let workItemIds: [String]
            if target == "mac" {
                guard let localDialogueCoordinator else {
                    throw DesktopCloudError.server("Mac 执行服务暂不可用，请重试")
                }
                let (_, receipt) = try localDialogueCoordinator.submit(deviceId: "local", requestId: requestId,
                    text: task, kind: "message", conversationId: requestId)
                workItemIds = receipt.workItemIds
            } else {
                guard let client = activeCloudClient else {
                    throw DesktopCloudError.server("请先连接 Amber 云端")
                }
                let receipt = try await client.submitDialogue(.init(requestId: requestId, conversationId: requestId,
                    text: task, replyTo: nil))
                workItemIds = receipt.workItemIds ?? []
            }
            storeDelegation(.init(requestId: requestId, conversationId: conversationId, target: target,
                title: String(task.prefix(60)), workItemIds: workItemIds), requestId: requestId, key: key)
            let label = target == "mac" ? "Mac" : "云端"
            return .success((.running, "已交给\(label)执行，结果会回到这条对话。", task, []))
        } catch {
            return .failure(error)
        }
    }

    func pollDelegatedResults() async {
        guard !delegatedResultsPollInFlight, let inserter = activeCrossDeviceCardInserter else { return }
        delegatedResultsPollInFlight = true
        defer { delegatedResultsPollInFlight = false }
        let key = pendingDelegationsKey
        for var pending in pendingDelegations(key: key).values {
            let label = pending.target == "mac" ? "Mac" : "云端"
            let detail: String
            let outcome: String?
            let attachments: [CrossDeviceCardAttachment]
            if pending.target == "mac" {
                guard let coordinator = localDialogueCoordinator, let workItemId = pending.workItemIds.first,
                      let event = coordinator.terminalResult(workItemId: workItemId) else { continue }
                detail = event.text
                outcome = event.outcome
                attachments = (event.attachments ?? []).map {
                    .init(name: $0.filename ?? "附件", mimeType: $0.mimeType, sizeBytes: $0.byteSize, relayId: $0.relayId)
                }
            } else {
                guard let client = activeCloudClient,
                      let (page, _) = try? await client.dialoguePage(conversationID: pending.requestId, after: pending.cursor),
                      activeCloudClient === client, !Task.isCancelled else { continue }
                guard let event = page.items.last(where: { event in
                    let matches = event.causedByRequestId == pending.requestId
                        || (event.workItemId.map { pending.workItemIds.contains($0) } == true)
                    return matches && (event.kind == "task_result"
                        || (event.kind == "assistant_reply" && event.workItemId == nil && !event.id.hasPrefix("ack:")))
                }) else {
                    pending.cursor = max(pending.cursor, page.nextCursor)
                    storeDelegation(pending, requestId: pending.requestId, key: key)
                    continue
                }
                detail = event.text
                outcome = event.outcome
                attachments = (event.attachments ?? []).map {
                    .init(name: $0.filename ?? "附件", mimeType: $0.mimeType, sizeBytes: $0.byteSize, relayId: $0.relayId)
                }
            }
            let summary = detail.isEmpty ? (attachments.isEmpty ? "执行已结束" : "已返回附件") : String(detail.prefix(160))
            let card = CrossDeviceCard(kind: .result, cardId: "result:\(pending.target):\(pending.requestId)",
                sourceDeviceId: pending.target, sourceDeviceName: label, title: pending.title,
                status: outcome == nil || outcome == "completed" ? .done : .failed,
                createdAt: Int64(Date().timeIntervalSince1970 * 1_000),
                payload: .init(targetLabel: label, summary: summary, detailText: detail,
                    attachments: attachments.isEmpty ? nil : attachments))
            if await inserter(card, pending.conversationId) {
                storeDelegation(nil, requestId: pending.requestId, key: key)
            }
        }
    }

    private static func mimeTypeForFilename(_ filename: String) -> String {
        let ext = (filename as NSString).pathExtension.lowercased()
        switch ext {
        case "pdf": return "application/pdf"
        case "docx": return "application/vnd.openxmlformats-officedocument.wordprocessingml.document"
        case "doc": return "application/msword"
        case "pptx": return "application/vnd.openxmlformats-officedocument.presentationml.presentation"
        case "xlsx": return "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "webp": return "image/webp"
        case "mp4": return "video/mp4"
        case "mov": return "video/quicktime"
        case "txt", "md": return "text/plain"
        case "json": return "application/json"
        default: return "application/octet-stream"
        }
    }

    /// 401 means the cloud revoked this device: drop the pairing everywhere, with the same explanation.
    @discardableResult
    private func forgetIfRevoked(_ error: Error) -> Bool {
        guard case DesktopCloudError.unauthorized = error else { return false }
        forget()
        notice = Notice(text: DesktopCloudError.unauthorized.localizedDescription, isError: true)
        return true
    }

    private func forget() {
        tokens.delete(key: Self.tokenKey)
        let revokedGatewayId = connection?.gatewayId
        if let gatewayId = revokedGatewayId {
            DesktopCloudPinnedKidStore(defaults: defaults).unpin(forGateway: gatewayId)
        }
        soulCoordinator?.detach(clearPendingForGateway: revokedGatewayId)
        memoryCoordinator?.detach(clearCursorForGateway: revokedGatewayId)
        deviceToolLoop?.detach()
        defaults.removeObject(forKey: Self.connectionKey)
        dialogueSession?.invalidate()
        dialogueSession = nil
        proactiveSummary = nil
        heartbeatError = nil
        isUpdatingHeartbeat = false
        connection = nil
        client = nil
        relayInboxItems = []
        pendingCrossDeviceApprovals = []
        busyCrossDeviceApprovalIds = []
        incomingHandoffs = []
        unifiedIncomingHandoffs = []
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
    }
}
