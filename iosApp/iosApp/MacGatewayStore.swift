import Foundation
#if canImport(LocalAuthentication)
import LocalAuthentication
import Synchronization
#endif
import Observation
import UIKit

enum MacGatewayDecisionSource: Equatable, Sendable {
    case foregroundApp
    case notification
}

protocol MacGatewayBiometricAuthenticating: Sendable {
    func verifyForegroundApproval(reason: String) async -> Bool
}

@MainActor
final class MacGatewayBiometricApprovalGate {
    private var isLocked = false
    private var waiters: [(id: UUID, continuation: CheckedContinuation<Bool, Never>)] = []

    var isActive: Bool { isLocked }

    @discardableResult
    func withExclusiveAccess<T>(_ operation: @MainActor () async -> T) async -> T? {
        guard !Task.isCancelled else { return nil }
        if isLocked {
            let id = UUID()
            let acquired = await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    waiters.append((id, continuation))
                }
            } onCancel: {
                Task { @MainActor in
                    guard let index = self.waiters.firstIndex(where: { $0.id == id }) else { return }
                    self.waiters.remove(at: index).continuation.resume(returning: false)
                }
            }
            guard acquired else { return nil }
        } else {
            isLocked = true
        }
        defer {
            if !waiters.isEmpty {
                waiters.removeFirst().continuation.resume(returning: true)
            } else {
                isLocked = false
            }
        }
        guard !Task.isCancelled else { return nil }
        return await operation()
    }
}

struct MacGatewayLocalBiometricAuthenticator: MacGatewayBiometricAuthenticating {
    func verifyForegroundApproval(reason: String) async -> Bool {
        #if canImport(LocalAuthentication)
        let context = Mutex(LAContext())
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                context.withLock { auth in
                    guard !Task.isCancelled, auth.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil) else {
                        continuation.resume(returning: false)
                        return
                    }
                    auth.evaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, localizedReason: reason) { success, _ in
                        continuation.resume(returning: success)
                    }
                }
            }
        } onCancel: {
            context.withLock { $0.invalidate() }
        }
        #else
        return false
        #endif
    }
}

final class MacGatewayPersistenceCoordinator: @unchecked Sendable {
    struct PendingDialogueWrite: @unchecked Sendable {
        let generation: UInt64
        let epoch: UInt64
        let identity: String?
        let commit: @Sendable (UInt64) -> Void
    }

    private let lock = NSLock()
    private var sessionEpoch: UInt64 = 0
    private var activeIdentity: String?
    private var dialogueWriteGeneration: UInt64 = 0
    private var pendingDialogueWrite: PendingDialogueWrite?
    private var isDialogueDrainScheduled = false

    static func identity(for connection: MacGatewayConnection?) -> String? {
        guard let connection else { return nil }
        return "\(connection.gatewayId)\u{0000}\(connection.deviceId)"
    }

    @discardableResult
    func advance(connection: MacGatewayConnection?) -> (epoch: UInt64, identity: String?) {
        lock.lock()
        defer { lock.unlock() }
        sessionEpoch &+= 1
        activeIdentity = Self.identity(for: connection)
        dialogueWriteGeneration &+= 1
        pendingDialogueWrite = nil
        return (sessionEpoch, activeIdentity)
    }

    func snapshot() -> (epoch: UInt64, identity: String?) {
        lock.lock()
        defer { lock.unlock() }
        return (sessionEpoch, activeIdentity)
    }

    func canCommit(epoch: UInt64, identity: String?) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return epoch == sessionEpoch && identity == activeIdentity
    }

    /// Replaces any queued async dialogue write with the newest snapshot (latest-wins).
    /// Returns `true` when the caller must schedule a drain pass on `persistenceQueue`.
    func enqueueLatestDialogueWrite(
        epoch: UInt64,
        identity: String?,
        commit: @escaping @Sendable (UInt64) -> Void
    ) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard epoch == sessionEpoch && identity == activeIdentity else { return false }
        dialogueWriteGeneration &+= 1
        pendingDialogueWrite = PendingDialogueWrite(
            generation: dialogueWriteGeneration,
            epoch: epoch,
            identity: identity,
            commit: commit
        )
        guard !isDialogueDrainScheduled else { return false }
        isDialogueDrainScheduled = true
        return true
    }

    func takeNextPendingDialogueWrite() -> PendingDialogueWrite? {
        lock.lock()
        defer { lock.unlock() }
        guard let write = pendingDialogueWrite else {
            isDialogueDrainScheduled = false
            return nil
        }
        pendingDialogueWrite = nil
        return write
    }

    /// Supersedes any pending async dialogue write before a synchronous commit.
    func claimImmediateDialogueWrite(epoch: UInt64, identity: String?) -> UInt64? {
        lock.lock()
        defer { lock.unlock() }
        guard epoch == sessionEpoch && identity == activeIdentity else { return nil }
        dialogueWriteGeneration &+= 1
        pendingDialogueWrite = nil
        return dialogueWriteGeneration
    }

    func isLatestDialogueWrite(generation: UInt64, epoch: UInt64, identity: String?) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return generation == dialogueWriteGeneration
            && epoch == sessionEpoch
            && identity == activeIdentity
    }
}

/// Owns the Mac Gateway pairing: persistence, APNs token upload and the status shown in Settings.
@MainActor
@Observable
final class MacGatewayStore {
    static let shared = MacGatewayStore(deferPersistedPayloadHydration: true)

    struct Notice: Equatable {
        var text: String
        var isError: Bool
    }

    nonisolated static let legacyConnectionKey = "macGateway.connection.v1"
    nonisolated static let legacyTokenKey = "macGateway.deviceToken"
    nonisolated static let shareCalendarUpcomingKey = "macGateway.deviceContext.shareCalendar"
    nonisolated static let importantCalendarSeriesKeysKey = "amber.deviceContext.importantSeriesKeys"
    nonisolated static let maxImportantCalendarSeriesKeys = 20
    nonisolated static let shareRemindersDueKey = "macGateway.deviceContext.shareReminders"
    nonisolated static let shareWorkspaceArtifactsKey = "macGateway.deviceContext.shareArtifacts"
    nonisolated static let pendingDeviceContextDeleteKey = "macGateway.deviceContext.pendingDelete"
    nonisolated static let cloudDialogueLastViewedSeqKey = "macGateway.cloudDialogue.lastViewedSeq"

    nonisolated let endpointRole: MacGatewayEndpointRole
    nonisolated var connectionStorageKey: String { endpointRole.connectionStorageKey }
    nonisolated var tokenStorageKey: String { endpointRole.tokenStorageKey }
    nonisolated var dialogueStorageKey: String { endpointRole.dialogueStorageKey }
    nonisolated var tasksStorageKey: String { endpointRole.tasksStorageKey }

    /// Independent local Mac slot owned by the root `.cloud` store so Cloud (`amberd`)
    /// and Mac (`amber-gateway`) stay paired and online simultaneously.
    @ObservationIgnored private(set) var macSlot: MacGatewayStore?
    var composerExecutionTarget: AmberComposerExecutionTarget = .local {
        didSet {
            if oldValue != composerExecutionTarget { notifyWatchRemoteStateChanged() }
        }
    }

    var effectiveComposerTarget: AmberComposerExecutionTarget {
        AmberHostSwitcherPillPolicy.normalizedTarget(composerExecutionTarget, cloudPaired: hasCloudConnection, macPaired: hasEffectiveMacTarget)
    }

    /// Preferred tab when opening the unified "Amber 多终端" settings page (e.g. after scanning a QR link).
    var preferredMultiDeviceTab: AmberMultiDeviceTab = .cloud

    var mac: MacGatewayStore { macSlot ?? self }

    func slot(for role: MacGatewayEndpointRole) -> MacGatewayStore {
        switch role {
        case .cloud:
            return self
        case .mac:
            return macSlot ?? self
        }
    }

    var hasCloudConnection: Bool { connection != nil }
    var hasMacConnection: Bool { macSlot?.connection != nil }
    var hasAnyPairedEndpoint: Bool { hasCloudConnection || hasMacConnection }

    var multiDeviceSummaryText: String {
        switch (hasCloudConnection, hasMacConnection) {
        case (true, true):
            return localized("云端 · Mac")
        case (true, false):
            return localized("云端")
        case (false, true):
            return localized("Mac")
        case (false, false):
            return ""
        }
    }

    nonisolated static let defaultAPNsEnvironment: String = {
        #if DEBUG
        "sandbox"
        #else
        "production"
        #endif
    }()

    /// Resolves the APNs environment (`"sandbox"` or `"production"`) from a raw
    /// `embedded.mobileprovision` CMS/PKCS#7 payload, falling back when absent or unreadable.
    nonisolated static func resolveAPNsEnvironment(
        mobileProvisionData: Data?,
        fallback: String = defaultAPNsEnvironment
    ) -> String {
        guard let data = mobileProvisionData, !data.isEmpty else { return fallback }
        let startMarker = Data("<plist".utf8)
        let endMarker = Data("</plist>".utf8)
        guard let startRange = data.range(of: startMarker),
              let endRange = data.range(of: endMarker, options: [], in: startRange.lowerBound..<data.endIndex) else {
            return fallback
        }
        let plistData = Data(data[startRange.lowerBound..<endRange.upperBound])
        guard let plist = try? PropertyListSerialization.propertyList(
            from: plistData,
            options: [],
            format: nil
        ) as? [String: Any],
              let entitlements = plist["Entitlements"] as? [String: Any],
              let rawEnv = entitlements["aps-environment"] as? String else {
            return fallback
        }
        switch rawEnv.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "development":
            return "sandbox"
        case "production":
            return "production"
        default:
            return fallback
        }
    }

    /// Reads the effective `aps-environment` from `embedded.mobileprovision` when present
    /// (e.g. local Release builds signed with Apple Development carry `development` -> `"sandbox"`),
    /// falling back to `#if DEBUG ? "sandbox" : "production"` when no profile is embedded.
    static var apnsEnvironment: String {
        let data = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision")
            .flatMap { try? Data(contentsOf: $0) }
        return resolveAPNsEnvironment(mobileProvisionData: data)
    }

    private(set) var connection: MacGatewayConnection? {
        didSet {
            publishBoard()
            if oldValue != connection {
                notifyWatchRemoteStateChanged()
            }
        }
    }
    private(set) var status: MacGatewayStatus? { didSet { publishBoard() } }
    /// nil until the first refresh after launch or pairing.
    var isReachable: Bool? {
        didSet {
            publishBoard()
            if oldValue != isReachable {
                notifyWatchRemoteStateChanged()
            }
        }
    }
    private(set) var isBusy = false
    private(set) var isSendingTestPush = false
    private(set) var pushError: String?
    /// Approvals being sent, by tool call id; their buttons show progress.
    private(set) var decidingCalls: Set<String> = []
    /// Tool call IDs whose remote approval was explicitly rejected with HTTP 403 by the Mac.
    /// Once marked, iOS locks the approval card to Mac-local-only approval and hides remote approve.
    private var localOnlyCallsBySession: [String: Set<String>] = [:]

    func wasRejectedAsLocalOnly(sessionKey: String, toolCallId: String) -> Bool {
        localOnlyCallsBySession[sessionKey]?.contains(toolCallId) == true
    }
    /// Amber scheduled tasks on the Mac; nil until fetched, or when Amber isn't running there.
    private(set) var schedules: [MacGatewaySchedule]?
    private(set) var schedulesError: String?
    private(set) var busySchedules: Set<String> = []
    /// The Mac's task board; nil until fetched, or when Amber isn't running there (see `boardItems`).
    private(set) var board: [MacGatewayBoardItem]? { didSet { publishBoard() } }
    /// The board as shown: the Mac's, or without Amber a read-only one built from the gateway's sessions.
    /// Stored, and written only on change, so views don't re-render on every poll.
    private(set) var boardItems: [MacGatewayBoardItem] = []
    /// Cards waiting on the user; empty while unpaired or unreachable, so a stale count never shows on Home.
    private(set) var needsYouItems: [MacGatewayBoardItem] = []
    /// Why the board came from the gateway alone (Amber not running, or an older gateway).
    private(set) var boardError: String?
    /// Cloud Self (/v2) agents, per-agent activity snapshots, and persisted native tasks.
    var cloudAgents: [MacGatewayCloudAgent] = []
    var cloudAgentActivities: [String: MacGatewayCloudAgentActivity] = [:]
    var cloudTasks: [MacGatewayCloudTaskRecord] = []
    var busyCloudTaskIds: Set<String> = []
    /// Deep-linked cloud task workItemId waiting for board sheet presentation (`amber://cloud-task/{id}`).
    var pendingCloudTaskWorkItemId: String? = nil
    /// Foreground device-context sharing toggles (B1 / X3: ALL default false).
    var shareCalendarUpcomingEnabled: Bool = false
    var importantCalendarSeriesKeys: Set<String> = []
    var shareRemindersDueEnabled: Bool = false
    var shareWorkspaceArtifactsEnabled: Bool = false
    @ObservationIgnored var deviceContextMutationTask: Task<Void, Never>?
    @ObservationIgnored nonisolated(unsafe) var calendarStoreChangedObserver: NSObjectProtocol?
    @ObservationIgnored var calendarChangedDebounceTask: Task<Void, Never>?
    @ObservationIgnored var pendingCalendarChange = false
    var deviceContextMetadata: IOSDeviceContextSnapshotMetadata? = nil
    var isSyncingDeviceContext: Bool = false
    var pendingDeviceContextRemoteDelete: Bool = false
    @ObservationIgnored var lastDeviceContextPushAt: Date? = nil
    var cloudDialogueEncodedBytes: Int = 0
    var cloudDialogueLastViewedSeq: Int64 = 0
    /// Explicit Paired Cloud Main Dialogue (/v2/dialogue/* & /v2/work-items/{id}/inputs|stop) state.
    var isCloudMainDialogueSelected = false
    var cloudDialogueConversationId: String? = nil
    var cloudDialogueCursor: Int64 = 0
    @ObservationIgnored var legacySilentOrigins = Set<MacGatewayMessageOriginRef>()
    var cloudDialogueEvents: [MacGatewayCloudDialogueEvent] = []
    var cloudWallFollowupEvents: [MacGatewayCloudDialogueEvent] = []
    var cloudDialogueTrimmedInputEventIds: Set<String> = []
    var cloudDialogueEntranceEventIds: Set<String> = []
    /// Low-frequency composer trigger; process/progress events do not change it.
    var cloudSuggestionReplyID: String?
    @ObservationIgnored var cloudSuggestionSequence: Int64 = 0
    var cloudDialogueReceipts: [String: MacGatewayCloudDialogueReceipt] = [:]
    var cloudDialogueFollowups: [MacGatewayCloudDialogueFollowupRecord] = []
    let cloudPersonaStatus = PersonaStatusOwner()
    var cloudPersonaRequestID: String?
    var cloudPersonaWorkItemID: String?
    var cloudPersonaStartCursor: Int64 = 0
    var cloudDialogueProgressByWorkItem: [String: MacGatewayCloudDialogueWorkItemProgress] = [:]
    var cloudDialogueSubmissions: [MacGatewayCloudDialoguePersistedSubmission] = []
    var cloudDialogueInitialHistoryThroughSeq: Int64?
    var cloudDialogueFirstSeenAtByEventId: [String: Date] = [:]
    @ObservationIgnored let cloudCompletionFeedback = ChatCompletionFeedback()
    var selectedCloudDialogueWorkItemId: String?
    var busyCloudDialogueRequestIds: Set<String> = []
    var dismissedUnifiedMacRunIds: Set<String> = []
    @ObservationIgnored var dismissedUnifiedMacRunIdOrder: [String] = []
    var cloudDialogueLastError: String?
    var cloudDialogueTransportState: MacGatewayCloudDialogueTransportState = .unknown
    var cloudDialogueFeatureSupport = MacGatewayDialogueFeatureSupport()
    var cloudDialogueInteractionHistoryCursor: Int64?
    var cloudDialogueReactionLedger = MacGatewayReactionFoldingLedger()
    var cloudDialogueAnimatedReactionKeys: Set<String> = []
    var cloudDialogueReactionNotice: String? = nil
    var cloudDialoguePendingReplyTo: MacGatewayCloudDialogueReplyTo? = nil
    /// Wave 1 iOS DeviceToolMailbox opt-in consent & foreground-aware long-poll loop (Cloud slot).
    let deviceToolConsent: IOSDeviceToolConsentStore
    @ObservationIgnored lazy var deviceToolLoop: IOSDeviceToolLoop = IOSDeviceToolLoop(
        executor: IOSDeviceToolExecutor(consentStore: deviceToolConsent),
        isAppActive: isApplicationForeground(),
        onRevoked: { [weak self] transport in
            guard let client = transport as? MacGatewayClient else { return }
            _ = self?.forgetIfRevoked(MacGatewayError.unauthorized, for: client)
        }
    )
    /// Wave 1 Amber Drop inbox items & online device capabilities snapshot.
    var relayInboxItems: [IOSRelayItemMetadata] = []
    private var relayRefreshGeneration: UInt64 = 0
    var isRefreshingRelay: Bool = false
    var relayError: String? = nil
    var pairedDevicesCapabilities: [IOSPairedDeviceCapabilitiesSnapshot] = []
    /// Peer Direct v1 local-link & hotspot direct session state (Cloud slot).
    var peerDirectReadyDeviceIds: Set<String> = []
    var peerDirectReadyPeersById: [String: PeerDirectAuthenticatedPeerInfo] = [:]
    var peerDirectTrustedPeers: [PeerDirectTrustedPeer] = []
    var peerDirectLocalIdentity: PeerDirectLocalIdentity? = nil
    @ObservationIgnored var peerDirectConnectionGeneration: UInt64 = 0
    @ObservationIgnored lazy var peerDirectIdentityStore = PeerDirectIdentityStore()
    @ObservationIgnored lazy var peerDirectTrustStore = PeerDirectTrustStore(defaults: defaults)
    @ObservationIgnored lazy var peerDirectNonceCache = PeerDirectNonceReplayCache()
    @ObservationIgnored lazy var peerDirectSessionManager = PeerDirectSessionManager(
        identityStore: peerDirectIdentityStore,
        trustStore: peerDirectTrustStore,
        nonceCache: peerDirectNonceCache
    )
    @ObservationIgnored lazy var peerDirectTransferManager = PeerDirectTransferManager()
    @ObservationIgnored lazy var peerDirectRouter = PeerDirectRouter(
        sessionManager: peerDirectSessionManager,
        transferManager: peerDirectTransferManager
    )
    @ObservationIgnored lazy var peerScreenPreviewController = PeerScreenPreviewController()
    @ObservationIgnored private var peerDirectWired = false
    /// Wave 2 Approve Anywhere, Live Presence, Unified Sync, Remote Screen Peek & Handoff state.
    var pendingCrossDeviceApprovals: [IOSPendingApprovalItem] = [] {
        didSet {
            // Refresh, event streams and local decisions all remove pending items here.
            guard !crossDeviceApprovalErrorsBySourceKey.isEmpty else { return }
            let now = Int64(Date().timeIntervalSince1970 * 1_000)
            let keys = Set(pendingCrossDeviceApprovals.lazy.filter { ($0.expiresAtMs ?? .max) > now }.map(\.sourceKey))
            let remaining = crossDeviceApprovalErrorsBySourceKey.filter { keys.contains($0.key) }
            if remaining != crossDeviceApprovalErrorsBySourceKey {
                crossDeviceApprovalErrorsBySourceKey = remaining
            }
        }
    }
    var busyCrossDeviceApprovalIds: Set<String> = []
    var crossDeviceApprovalErrorsBySourceKey: [String: String] = [:]
    @ObservationIgnored var approvalRefreshGeneration = 0
    @ObservationIgnored var handoffRefreshGeneration = 0
    var shareLiveDevicePresenceEnabled: Bool = false
    @ObservationIgnored var lastLivePresencePushAt: Date? = nil
    @ObservationIgnored var lastLivePresenceState: String? = nil
    var incomingHandoffs: [IOSHandoffItem] = []
    /// Plan A Phase 1: Real-time device events consumer, remote passive checkpoints, and proactive whispers.
    var remoteSessionCheckpoints: [IOSDeviceSessionCheckpoint] = []
    var pendingProactiveWhispers: [IOSProactiveWhisperEvent] = []
    @ObservationIgnored var deviceEventsPollSupported = true
    @ObservationIgnored var deviceSessionCheckpointsSupported = true
    @ObservationIgnored var deviceEventsLongPollTask: Task<Void, Never>?
    @ObservationIgnored var deviceEventsLongPollGeneration: UInt64 = 0
    @ObservationIgnored var lastDeviceEventSeq: Int64 = 0
    @ObservationIgnored var lastDeviceEventStreamID: UUID?
    @ObservationIgnored var checkpointRefreshGeneration = 0
    @ObservationIgnored var passiveCheckpointDebounceTask: Task<Void, Never>?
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
    /// P0 Cross-Device Unified Contract state (inbox polling, 404 degradation, recent activities, card insertion).
    var cloudFeatureAvailability = CrossDeviceCloudFeatureAvailability()
    var crossDeviceTasks: [String: IOSCrossDeviceTask] = [:]
    var recentCallReceipts: [CrossDeviceInboxCallReceipt] = []
    @ObservationIgnored var lastCrossDeviceInboxCursorMs: Int64 = 0
    @ObservationIgnored var crossDeviceInboxPollingTask: Task<Void, Never>?
    @ObservationIgnored var crossDeviceInboxPollInFlight = false
    /// Phase 2 §2.2: SSE real-time event stream state & reconnect bookkeeping.
    var crossDeviceEventStreamState: CrossDeviceEventStreamState = .stopped
    @ObservationIgnored var lastCrossDeviceEventSeq: Int64 = 0
    @ObservationIgnored var crossDeviceEventStreamTask: Task<Void, Never>?
    @ObservationIgnored var crossDeviceEventStreamFallbackTimerTask: Task<Void, Never>?
    @ObservationIgnored var crossDeviceEventStreamGeneration: UInt64 = 0
    @ObservationIgnored var crossDeviceEventStreamReconnectBaseSeconds: [Double] = [1, 2, 4, 8, 15]
    @ObservationIgnored var crossDeviceEventStreamFallbackDelaySeconds: Double = 5.0
    @ObservationIgnored var crossDeviceEventStreamHalfOpenTimeoutSeconds: Double = 45.0
    @ObservationIgnored var writtenBackDelegationKeys: Set<String> = []
    @ObservationIgnored var retryDelegatedResults: [String: MacGatewayCloudDialogueEvent] = [:]
    // In-memory counters only. Never retain a payload, device or conversation identifier.
    @ObservationIgnored var finalVisibleInsertCount = 0
    @ObservationIgnored var duplicateSuppressedCount = 0
    @ObservationIgnored var returnHandoffsInFlight: Set<String> = []
    @ObservationIgnored var pendingReturnResultHandoffsByConversation: [String: [IOSHandoffItem]] = [:]
    @ObservationIgnored var flushingReturnResultConversations: Set<String> = []
    @ObservationIgnored var autoAcceptingHandoffIds: Set<String> = []
    @ObservationIgnored var roundtripReturnRetriesInFlight: Set<String> = []
    @ObservationIgnored var callWritebacksInFlight: Set<String> = []
    @ObservationIgnored var activeCrossDeviceConversationExists: (@MainActor (String) async -> Bool?)?
    @ObservationIgnored var activeReturnResultConversationBusy: (@MainActor (String) -> Bool)? = nil
    @ObservationIgnored var continueDeviceReply: (@MainActor (CrossDeviceReply) -> Void)?
    @ObservationIgnored var activeCrossDeviceCardInserter: (@MainActor (CrossDeviceCard, String?) async -> Bool)? = nil
    @ObservationIgnored weak var collabModel: ChatViewModel?
    @ObservationIgnored var resumingCollab = false
    @ObservationIgnored var centerDeliveries = Set<String>()
    @ObservationIgnored var collabSummaryGenerator: ((String) async -> String?)?
    var collabBoardRevision = 0
    @ObservationIgnored var syncingCollab = false
    @ObservationIgnored var collabWatch: Task<Void, Never>?
    @ObservationIgnored var reconciledCollabScope: String?
    @ObservationIgnored var activeCrossDeviceAssistantMessageInserter: (@MainActor (_ dedupeKey: String, _ text: String, _ sourceLabel: String, _ imageDataURLs: [String], _ files: [CrossDeviceCardAttachment], _ conversationId: String?) async -> Bool)? = nil
    @ObservationIgnored var activeIncomingHandoffAutoAcceptor: (@MainActor (IOSHandoffItem) async -> Bool)? = nil
    @ObservationIgnored var activeRoundtripMessageIngestor: (@MainActor (IOSHandoffItem, Bool) async -> Bool)? = nil
    @ObservationIgnored var activePendingRoundtripResumer: (@MainActor () async -> Void)? = nil
    @ObservationIgnored var activeBackgroundRoundtripFastReplier: (@MainActor () async -> Bool)? = nil
    @ObservationIgnored var activeRoundtripContextProvider: (@MainActor (_ conversationId: String?, _ message: String) async -> (recentMessages: [CrossDeviceHandoffMessage], continuity: IOSHandoffContinuityPacket?, title: String?)?)? = nil
    @ObservationIgnored var activeCrossDeviceCardStatusUpdater: (@MainActor (String, CrossDeviceCard.Status, String?) async -> Void)? = nil
    @ObservationIgnored var activeConversationHandoffProvider: (@MainActor () -> IOSHandoffCreateRequest?)? = nil
    @ObservationIgnored var activeConversationFullHandoffProvider: (@MainActor (_ targetDeviceId: String?, _ pendingTask: String?, _ conversationId: String?, _ returningResult: Bool) async -> CrossDeviceHandoffCreateRequest?)? = nil
    /// Cloud configuration (/v2 config API): non-secret remote view plus fetch/
    /// import state. Owned here so behavior extensions in CloudConfigStore.swift
    /// stay tracked by @Observable.
    var cloudConfig: IOSCloudConfigSnapshot?
    var cloudConfigReadIssue: CloudConfigReadIssue?
    var cloudConfigLoading = false
    var cloudImporting = false
    /// The gateway's import kid no longer matches the pinned one — the UI shows
    /// the explicit re-trust action (`resetCloudImportKeyTrust`).
    var cloudImportKeyChanged = false
    /// Import idempotency state: the requestId is bound to the operation's
    /// semantic hash, so retries of the same selection replay while a changed
    /// selection gets a fresh id (same id + different operation → server 409).
    /// A successful receipt ends the operation — the next submit gets a new id.
    @ObservationIgnored var pendingImportOperation = IOSCloudPendingOperation()
    var pendingPairing: MacGatewayPairingPayload?
    /// Non-secret summary of the most recent single-scan pairing bootstrap sync.
    var lastBootstrapSyncSummary: IOSPairingBootstrapSyncSummary?
    var notice: Notice?

    struct TerminalCloudTaskDetailRetryState {
        var failureCount: Int = 0
        var nextRetryAt: Date = .distantPast
    }

    // Scoped dialogue polling restarts when pairing replaces a client without changing connection metadata.
    var client: MacGatewayClient? {
        didSet {
            guard oldValue !== client else { return }
            lastUploadedPushToken = nil
            pendingCrossDeviceApprovals = []
            busyCrossDeviceApprovalIds = []
            incomingHandoffs = []
            autoAcceptingHandoffIds.removeAll()
            pendingReturnResultHandoffsByConversation.removeAll()
            flushingReturnResultConversations.removeAll()
            remoteSessionCheckpoints = []
            pendingProactiveWhispers = []
            deviceEventsPollSupported = true
            deviceSessionCheckpointsSupported = true
            deviceEventsLongPollGeneration &+= 1
            deviceEventsLongPollTask?.cancel()
            deviceEventsLongPollTask = nil
            lastDeviceEventSeq = 0
            lastDeviceEventStreamID = nil
            passiveCheckpointDebounceTask?.cancel()
            passiveCheckpointDebounceTask = nil
            todoSyncTask?.cancel()
            todoSyncTask = nil
            remoteScreenPeekImageData = nil
            remoteScreenPeekDeviceID = nil
            activeRemoteScreenCardID = nil
            remoteScreenPeekDeviceName = nil
            remoteScreenPeekStatus = nil
            isPeekingRemoteScreen = false
            lastDeviceContextPushAt = nil
            calendarChangedDebounceTask?.cancel()
            pendingCalendarChange = false
            lastLivePresencePushAt = nil
            lastLivePresenceState = nil
            cloudFeatureAvailability.reset()
            recentCallReceipts = []
            crossDeviceTasks = [:]
            lastCrossDeviceInboxCursorMs = 0
            crossDeviceInboxPollingTask?.cancel()
            crossDeviceInboxPollingTask = nil
            crossDeviceEventStreamGeneration &+= 1
            crossDeviceEventStreamTask?.cancel()
            crossDeviceEventStreamTask = nil
            crossDeviceEventStreamFallbackTimerTask?.cancel()
            crossDeviceEventStreamFallbackTimerTask = nil
            crossDeviceEventStreamState = .stopped
            lastCrossDeviceEventSeq = 0
            if endpointRole == .cloud {
                deviceToolLoop.setLongPollPaused(false)
            }
        }
    }
    @ObservationIgnored private var lastUploadedPushToken: String?
    @ObservationIgnored private var pushRegistrationTask: Task<Void, Never>?
    @ObservationIgnored private var isUnregisteringPush = false
    @ObservationIgnored private var apnsToken: String?
    @ObservationIgnored var cloudPollTask: Task<Void, Never>?
    @ObservationIgnored var cloudDialoguePollTask: Task<Void, Never>?
    @ObservationIgnored var isAppInBackground = false
    @ObservationIgnored var cloudDialogueIdlePollStreak = 0
    @ObservationIgnored var isCloudDialoguePollSleeping = false
    @ObservationIgnored var cloudDialoguePollStepDurations: [Duration] = [
        .seconds(1), .seconds(2), .seconds(3), .seconds(5)
    ]
    @ObservationIgnored var terminalCloudTaskDetailRetryState: [String: TerminalCloudTaskDetailRetryState] = [:]
    /// Bumped per request so a slower, older response never overwrites a newer one (polls, pull to refresh and
    /// the refresh after a decision overlap).
    @ObservationIgnored var requestGeneration = (status: 0, schedules: 0, board: 0, cloudAgents: 0)
    @ObservationIgnored var hasCheckedCloudSoulOnConnect = false
    @ObservationIgnored var initialCloudSoulSync: Task<Void, Never>?
    @ObservationIgnored weak var boundSoulStore: AgentSoulStore?
    @ObservationIgnored weak var boundSharedSettings: IOSSharedSettingsStore? {
        didSet {
            macSlot?.boundSharedSettings = boundSharedSettings
        }
    }
    @ObservationIgnored var boundRuleStore: IOSProceduralRuleStore = .shared
    @ObservationIgnored var onDismissedProactiveSignalIdsReceived: (@MainActor ([String]) -> Void)?
    @ObservationIgnored let dialogueFiles: MacGatewayDialogueFiles?
    @ObservationIgnored let persistenceCoordinator = MacGatewayPersistenceCoordinator()
    @ObservationIgnored let deferPersistedPayloadHydration: Bool
    @ObservationIgnored var initialPayloadHydrationTask: Task<Void, Never>?
    @ObservationIgnored var hasHydratedInitialPayloads = false
    @ObservationIgnored var scopedDialogueHistories: [ObjectIdentifier: WeakScopedDialogueHistoryBox] = [:]
    var scopedDelegatedConversationIds: Set<String> = []
    var crossDeviceEventStreamReconnectRevision: Int = 0
    @ObservationIgnored let chatSync = IOSChatSync()
    @ObservationIgnored let defaults: UserDefaults
    @ObservationIgnored private let biometricAuthenticator: any MacGatewayBiometricAuthenticating
    @ObservationIgnored let biometricApprovalGate: MacGatewayBiometricApprovalGate
    @ObservationIgnored let isApplicationForeground: @MainActor () -> Bool
    @ObservationIgnored let isApplicationInBackground: @MainActor () -> Bool
    @ObservationIgnored private let loadToken: @Sendable (String) -> String?
    @ObservationIgnored private let saveToken: @Sendable (String, String) -> Bool
    @ObservationIgnored private let deleteToken: @Sendable (String) -> Void

    init(
        defaults: UserDefaults = .standard,
        dialogueDirectory: URL? = nil,
        biometricAuthenticator: any MacGatewayBiometricAuthenticating = MacGatewayLocalBiometricAuthenticator(),
        biometricApprovalGate: MacGatewayBiometricApprovalGate? = nil,
        isApplicationForeground: (@MainActor () -> Bool)? = nil,
        isApplicationInBackground: (@MainActor () -> Bool)? = nil,
        endpointRole: MacGatewayEndpointRole = .cloud,
        isChildSlot: Bool = false,
        deferPersistedPayloadHydration: Bool = false,
        loadToken: @escaping @Sendable (String) -> String? = { IOSCredentialSideTable.load(key: $0) },
        saveToken: @escaping @Sendable (String, String) -> Bool = { IOSCredentialSideTable.store(key: $0, value: $1) },
        deleteToken: @escaping @Sendable (String) -> Void = { IOSCredentialSideTable.delete(key: $0) }
    ) {
        self.deferPersistedPayloadHydration = deferPersistedPayloadHydration
        let resolvedBiometricGate = biometricApprovalGate ?? MacGatewayBiometricApprovalGate()
        let resolvedForeground: @MainActor () -> Bool = isApplicationForeground ?? { @MainActor in
            let app = UIApplication.shared
            if app.applicationState == .background { return false }
            if app.applicationState == .active { return true }
            return app.connectedScenes.contains { scene in
                (scene as? UIWindowScene)?.activationState == .foregroundActive
            }
        }
        let resolvedBackground: @MainActor () -> Bool = isApplicationInBackground ?? (
            isApplicationForeground != nil
                ? { @MainActor in !resolvedForeground() }
                : { @MainActor in UIApplication.shared.applicationState == .background }
        )
        let directory = dialogueDirectory ?? (defaults === UserDefaults.standard
            ? MacGatewayDialogueFiles.applicationDirectory : nil)
        self.dialogueFiles = directory.map { MacGatewayDialogueFiles(directory: $0, role: endpointRole) }
        if defaults === UserDefaults.standard, endpointRole == .cloud {
            self.onDismissedProactiveSignalIdsReceived = { signalIds in
                _ = AgentNotesStore.shared.mergeArchivedCloudSignalIds(signalIds)
            }
        }
        self.endpointRole = endpointRole
        self.defaults = defaults
        self.deviceToolConsent = IOSDeviceToolConsentStore(defaults: defaults)
        self.biometricAuthenticator = biometricAuthenticator
        self.biometricApprovalGate = resolvedBiometricGate
        self.isApplicationForeground = resolvedForeground
        self.isApplicationInBackground = resolvedBackground
        self.loadToken = loadToken
        self.saveToken = saveToken
        self.deleteToken = deleteToken

        if !isChildSlot, endpointRole == .cloud {
            Self.migrateLegacySingleSlotIfNeeded(
                defaults: defaults,
                loadToken: loadToken,
                saveToken: saveToken,
                deleteToken: deleteToken
            )
        }

        if endpointRole == .cloud {
            self.shareCalendarUpcomingEnabled = defaults.bool(forKey: Self.shareCalendarUpcomingKey)
            let savedSeriesKeys = defaults.stringArray(forKey: Self.importantCalendarSeriesKeysKey) ?? []
            self.importantCalendarSeriesKeys = Set(
                savedSeriesKeys
                    .filter { Self.isValidCalendarSeriesKey($0) }
                    .prefix(Self.maxImportantCalendarSeriesKeys)
            )
            self.shareRemindersDueEnabled = defaults.bool(forKey: Self.shareRemindersDueKey)
            self.shareWorkspaceArtifactsEnabled = defaults.bool(forKey: Self.shareWorkspaceArtifactsKey)
            self.shareLiveDevicePresenceEnabled = defaults.bool(forKey: Self.shareLiveDevicePresenceKey)
            self.pendingDeviceContextRemoteDelete = defaults.bool(forKey: Self.pendingDeviceContextDeleteKey)
            self.cloudDialogueLastViewedSeq = Int64(defaults.integer(forKey: Self.cloudDialogueLastViewedSeqKey))
            self.updateCalendarChangedObserverIfNeeded()
        }

        loadPersistedConnection()
        if endpointRole == .cloud {
            wirePeerDirectRuntimeIfNeeded()
            syncPeerDirectDomainFromCurrentConnection()
            bindCloudSoulStoreIfNeeded()
            startInitialCloudSoulSync()
        }

        if !isChildSlot, endpointRole == .cloud {
            self.macSlot = MacGatewayStore(
                defaults: defaults,
                dialogueDirectory: directory,
                biometricAuthenticator: biometricAuthenticator,
                biometricApprovalGate: resolvedBiometricGate,
                isApplicationForeground: resolvedForeground,
                isApplicationInBackground: resolvedBackground,
                endpointRole: .mac,
                isChildSlot: true,
                deferPersistedPayloadHydration: deferPersistedPayloadHydration,
                loadToken: loadToken,
                saveToken: saveToken,
                deleteToken: deleteToken
            )
        }

        #if DEBUG
        if !isChildSlot {
            if ProcessInfo.processInfo.environment["AMBER_MAC_BOARD_FIXTURE"] == "1" { loadBoardFixture() }
            if ProcessInfo.processInfo.environment["AMBER_CLOUD_CONFIG_FIXTURE"] == "1" { loadCloudConfigFixture() }
        }
        #endif
    }

    deinit {
        if let observer = calendarStoreChangedObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    /// A notification can launch the app before the first unlock makes its Keychain token available.
    func restorePairingIfNeeded() {
        if connection == nil, client == nil,
           defaults.data(forKey: connectionStorageKey) != nil || defaults.data(forKey: Self.legacyConnectionKey) != nil {
            loadPersistedConnection()
            if endpointRole == .cloud {
                bindCloudSoulStoreIfNeeded(boundSoulStore ?? .shared)
                startInitialCloudSoulSync()
            }
        }
    }

    private func loadPersistedConnection() {
        if let data = defaults.data(forKey: connectionStorageKey),
           var saved = try? JSONDecoder().decode(MacGatewayConnection.self, from: data),
           let token = loadToken(tokenStorageKey) {
            if saved.role == nil {
                saved.role = endpointRole
            }
            persistenceCoordinator.advance(connection: saved)
            connection = saved
            client = MacGatewayClient(addrs: saved.addrs, port: saved.port, fingerprint: saved.fingerprint, token: token)
            if endpointRole == .cloud, let client {
                deviceToolLoop.attach(transport: client)
            }
            if deferPersistedPayloadHydration {
                scheduleAsyncPersistedPayloadHydration(for: saved)
            } else {
                hasHydratedInitialPayloads = true
                loadPersistedCloudTasks()
                loadPersistedCloudDialogueState()
            }
            return
        }
        // Fallback if migration could not write the new Keychain key: keep the legacy pairing alive in memory.
        if let legacyData = defaults.data(forKey: Self.legacyConnectionKey),
           var legacySaved = try? JSONDecoder().decode(MacGatewayConnection.self, from: legacyData),
           MacGatewayEndpointRole.inferMigrationRole(for: legacySaved) == endpointRole,
           let legacyToken = loadToken(Self.legacyTokenKey) {
            legacySaved.role = endpointRole
            persistenceCoordinator.advance(connection: legacySaved)
            connection = legacySaved
            client = MacGatewayClient(addrs: legacySaved.addrs, port: legacySaved.port, fingerprint: legacySaved.fingerprint, token: legacyToken)
            if endpointRole == .cloud, let client {
                deviceToolLoop.attach(transport: client)
            }
            if deferPersistedPayloadHydration {
                scheduleAsyncPersistedPayloadHydration(for: legacySaved)
            } else {
                hasHydratedInitialPayloads = true
                loadPersistedCloudTasks()
                loadPersistedCloudDialogueState()
            }
            return
        }
        hasHydratedInitialPayloads = true
        persistenceCoordinator.advance(connection: nil)
    }

    /// Migrates a pre-Plan-2 single-slot pairing (`macGateway.connection.v1` + `macGateway.deviceToken`)
    /// into its inferred dual-slot key (`.cloud` or `.mac`) without losing user credentials or state.
    private static func migrateLegacySingleSlotIfNeeded(
        defaults: UserDefaults,
        loadToken: @Sendable (String) -> String?,
        saveToken: @Sendable (String, String) -> Bool,
        deleteToken: @Sendable (String) -> Void
    ) {
        let hasCloudV2 = defaults.data(forKey: MacGatewayEndpointRole.cloud.connectionStorageKey) != nil
        let hasMacV2 = defaults.data(forKey: MacGatewayEndpointRole.mac.connectionStorageKey) != nil
        guard !hasCloudV2, !hasMacV2 else { return }
        guard let legacyData = defaults.data(forKey: legacyConnectionKey),
              var saved = try? JSONDecoder().decode(MacGatewayConnection.self, from: legacyData),
              let legacyToken = loadToken(legacyTokenKey),
              !legacyToken.isEmpty else {
            return
        }
        let targetRole = MacGatewayEndpointRole.inferMigrationRole(for: saved)
        saved.role = targetRole
        guard let encoded = try? JSONEncoder().encode(saved) else { return }
        guard saveToken(targetRole.tokenStorageKey, legacyToken) else {
            // Keep legacy keys intact so `loadPersistedConnection()` can still recover the pairing.
            return
        }
        defaults.set(encoded, forKey: targetRole.connectionStorageKey)
        if targetRole == .mac {
            if let oldDialogue = defaults.data(forKey: MacGatewayEndpointRole.cloud.dialogueStorageKey),
               defaults.data(forKey: MacGatewayEndpointRole.mac.dialogueStorageKey) == nil {
                defaults.set(oldDialogue, forKey: MacGatewayEndpointRole.mac.dialogueStorageKey)
                defaults.removeObject(forKey: MacGatewayEndpointRole.cloud.dialogueStorageKey)
            }
            if let oldTasks = defaults.data(forKey: MacGatewayEndpointRole.cloud.tasksStorageKey),
               defaults.data(forKey: MacGatewayEndpointRole.mac.tasksStorageKey) == nil {
                defaults.set(oldTasks, forKey: MacGatewayEndpointRole.mac.tasksStorageKey)
                defaults.removeObject(forKey: MacGatewayEndpointRole.cloud.tasksStorageKey)
            }
        }
        defaults.removeObject(forKey: legacyConnectionKey)
        deleteToken(legacyTokenKey)
    }

    func configureForTesting(
        role: MacGatewayEndpointRole = .cloud,
        connection: MacGatewayConnection,
        client: MacGatewayClient
    ) {
        if role != endpointRole {
            slot(for: role).configureForTesting(role: role, connection: connection, client: client)
            return
        }
        var tagged = connection
        tagged.role = endpointRole
        persistenceCoordinator.advance(connection: tagged)
        self.connection = tagged
        self.client = client
        self.isReachable = true
        self.localOnlyCallsBySession = [:]
        self.cloudDialogueTransportState = .unknown
        self.hasCheckedCloudSoulOnConnect = false
        if endpointRole == .cloud {
            deviceToolLoop.attach(transport: client)
            let previousSoulStore = boundSoulStore ?? .shared
            bindCloudSoulStoreIfNeeded(previousSoulStore)
        }
        loadPersistedCloudTasks()
        loadPersistedCloudDialogueState()
    }

    #if DEBUG
    /// Simulator screenshots of every board group without a Mac: no client, so nothing is sent anywhere.
    func loadBoardFixture() {
        let now = Date()
        connection = MacGatewayConnection(gatewayId: "fixture", name: "Studio Mac", addrs: [], port: 1, fingerprint: "", deviceId: "d")
        client = nil
        isReachable = true
        let statusJSON = #"""
        {"gateway":{"id":"fixture","name":"Studio Mac"},"device":{"id":"d","name":"iPhone","pushRegistered":true},"serverTime":1800000000,"synaraURL":"https://synara.local/tasks",
         "health":{"sampledAt":1799999980,"diskFreeBytes":248000000000,"batteryPercent":86,"onBattery":false,"memoryPressure":"normal","thermal":"nominal"},
         "sessions":[]}
        """#
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        status = try? decoder.decode(MacGatewayStatus.self, from: Data(statusJSON.utf8))
        func item(_ id: String, _ kind: MacGatewayBoardItem.Kind, _ column: MacGatewayBoardItem.Column, _ title: String,
                  _ detail: String, ago: TimeInterval = 0, schedule: String? = nil, next: Date? = nil, reply: Bool = false,
                  failed: Bool = false, approval: MacGatewayBoardItem.Approval? = nil) -> MacGatewayBoardItem {
            MacGatewayBoardItem(id: id, kind: kind, column: column, title: title, detail: detail, updatedAt: now - ago,
                                scheduleId: schedule, nextRunAt: next, waitingForReply: reply, failed: failed, approval: approval)
        }
        board = [
            item("run:A", .run, .needsYou, "每日新闻汇总", "等你确认 · workspace_file_write", ago: 120, schedule: "A",
                 approval: .init(sessionKey: "amber:r1", toolCallId: "c1", tool: "workspace_file_write",
                                 detail: "path: notes/2026-10-27.md", highRisk: false)),
            item("run:B", .run, .needsYou, "清理下载文件夹", "等你确认 · shell_run", ago: 300, schedule: "B",
                 approval: .init(sessionKey: "amber:r2", toolCallId: "c2", tool: "shell_run",
                                 detail: "rm -rf ~/Downloads/tmp", highRisk: true)),
            item("session:claude:s1", .agentSession, .needsYou, "实现 iOS 任务看板", "Claude Code · Synara · 等你回复", ago: 60, reply: true),
            item("session:codex:s2", .agentSession, .running, "修复网关推送", "Codex · 运行中", ago: 30),
            item("schedule:C", .schedule, .scheduled, "周报", "每周五 17:30", schedule: "C", next: now + 3 * 3600),
            item("done:R1", .run, .done, "每日新闻汇总", "整理了 12 条新闻，没有需要你关注的", ago: 86_400, schedule: "A"),
            item("done:R2", .run, .done, "清理下载文件夹", "磁盘空间不足", ago: 2 * 86_400, schedule: "B", failed: true),
        ]
        schedules = [
            MacGatewaySchedule(id: "C", name: "周报", rule: "每周五 17:30", enabled: true, running: false, nextRunAt: now + 3 * 3600,
                               autoApprovesHighRisk: false),
            MacGatewaySchedule(id: "D", name: "备份照片", rule: "每天 03:00", enabled: false, running: false, autoApprovesHighRisk: false),
        ]
    }

    func resetBoardFixtureForTesting() {
        connection = nil
        status = nil
        isReachable = nil
        board = nil
        schedules = nil
        notice = nil
    }

    func loadCloudConfigFixture() {
        connection = MacGatewayConnection(
            gatewayId: "fixture-cloud",
            name: "Amber Cloud",
            addrs: [],
            port: 1,
            fingerprint: "",
            deviceId: "d"
        )
        client = nil
        isReachable = true
        cloudConfig = IOSCloudConfigSnapshot(
            gatewayId: "fixture-cloud",
            revision: 4,
            model: .init(
                provider: "openai",
                modelId: "deepseek-v4.1-flash",
                baseUrl: "https://opencode.ai/zen/v1",
                keyConfigured: true
            ),
            search: [
                .init(type: "bing", name: "Bing", enabled: true, requiresKey: false, keyConfigured: false),
                .init(type: "duckduckgo", name: "DuckDuckGo", enabled: true, requiresKey: false, keyConfigured: false),
                .init(type: "exa", name: "Exa", enabled: false, requiresKey: true, keyConfigured: false),
                .init(type: "brave", name: "Brave", enabled: false, requiresKey: true, keyConfigured: false),
            ],
            searchSources: ["bing", "duckduckgo"],
            searchMode: "fallback",
            supportedModelProviders: ["openai", "claude"],
            supportedSearchSources: ["bing", "duckduckgo", "exa", "brave"]
        )
    }

    func applyDebugFixtureModelSwitch(provider: String, providerName: String, modelId: String, baseUrl: String) {
        guard var next = cloudConfig else { return }
        next.revision += 1
        next.model = .init(provider: provider, modelId: modelId, baseUrl: baseUrl, keyConfigured: true)
        cloudConfig = next
        notice = Notice(text: "已切换云端配置为 \(providerName) · \(modelId)，新任务开始使用", isError: false)
    }
    #endif

    // MARK: - App lifecycle

    /// Apple recommends re-registering on every launch; the token can change after restores and updates.
    func applicationDidFinishLaunching() {
        guard hasAnyPairedEndpoint else { return }
        UIApplication.shared.registerForRemoteNotifications()
    }

    /// Coordinates foreground/background polling across both Cloud and Mac slots.
    /// Background only pauses polling when completely idle (no awaiting reply, no active workItem, no active cloudTask).
    func setAppInBackground(_ inBackground: Bool) {
        let changed = isAppInBackground != inBackground
        isAppInBackground = inBackground
        macSlot?.setAppInBackground(inBackground)

        if inBackground {
            if endpointRole == .cloud {
                peerScreenPreviewController.updateVisibility(
                    conversationId: nil,
                    isChatTabVisible: false,
                    isAppForeground: false
                )
                Task { [weak self] in
                    await self?.peerDirectSessionManager.setForegroundActive(false)
                }
            }
            if shouldSuspendCloudDialoguePollingInBackground {
                stopCloudDialoguePolling()
            }
            if !hasActiveCloudTasks {
                stopCloudTaskPolling()
            }
        } else {
            if endpointRole == .cloud {
                Task { [weak self] in
                    guard let self else { return }
                    await self.peerDirectSessionManager.setForegroundActive(true)
                    await self.deviceToolLoop.announcePeerDirectIdentityIfNeeded()
                    await self.refreshPairedDevicesCapabilities()
                }
            }
            cloudDialogueIdlePollStreak = 0
            if changed {
                if cloudDialoguePollTask != nil {
                    stopCloudDialoguePolling()
                }
                if shouldPollCloudDialogue {
                    // Starting the loop runs an immediate catch-up poll before the 1s sleep.
                    startCloudDialoguePollingIfNeeded()
                }
            } else if shouldPollCloudDialogue {
                startCloudDialoguePollingIfNeeded()
            }
            if hasActiveCloudTasks {
                startCloudTaskPollingIfNeeded()
            }
        }
    }

    func didRegisterForRemoteNotifications(deviceToken: Data) {
        let hex = deviceToken.map { String(format: "%02x", $0) }.joined()
        apnsToken = hex
        macSlot?.apnsToken = hex
        if connection != nil {
            Task { await uploadPushToken(hex) }
        }
        if let macSlot, macSlot.connection != nil {
            Task { await macSlot.uploadPushToken(hex) }
        }
    }

    func didFailToRegisterForRemoteNotifications(_ error: Error) {
        if connection != nil {
            pushError = error.localizedDescription
        }
        if let macSlot, macSlot.connection != nil {
            macSlot.pushError = error.localizedDescription
        }
    }

    // MARK: - Pairing

    /// Deep link entry (system camera scan or AirDrop). Pairing still needs an explicit confirmation.
    func receivePairingLink(_ link: String, preferredRole: MacGatewayEndpointRole? = nil) {
        guard let payload = MacGatewayPairingPayload.parse(link) else {
            let errorNotice = Notice(text: localized("配对链接无效，请在终端重新生成配对链接"), isError: true)
            if let preferredRole, preferredRole != endpointRole {
                slot(for: preferredRole).notice = errorNotice
            } else {
                notice = errorNotice
            }
            return
        }
        let targetRole = preferredRole ?? MacGatewayEndpointRole.inferPairingRole(for: payload)
        if endpointRole == .cloud {
            preferredMultiDeviceTab = AmberMultiDeviceTab(role: targetRole)
        }
        let targetSlot = slot(for: targetRole)
        targetSlot.pendingPairing = payload
        targetSlot.notice = nil
    }

    func pasteLinkFromClipboard(for role: MacGatewayEndpointRole? = nil) {
        receivePairingLink(UIPasteboard.general.string ?? "", preferredRole: role ?? endpointRole)
    }

    func confirmPairing(
        for role: MacGatewayEndpointRole? = nil,
        sharedSettings: IOSSharedSettingsStore? = nil,
        soulStore: AgentSoulStore? = nil,
        ruleStore: IOSProceduralRuleStore? = nil,
        pairingTransport: MacGatewayClient.Transport? = nil,
        storeToken: ((String, String) -> Bool)? = nil
    ) async {
        let targetRole = role ?? endpointRole
        if targetRole != endpointRole {
            await slot(for: targetRole).confirmPairing(
                for: targetRole,
                sharedSettings: sharedSettings ?? boundSharedSettings,
                soulStore: soulStore ?? boundSoulStore,
                ruleStore: ruleStore ?? boundRuleStore,
                pairingTransport: pairingTransport,
                storeToken: storeToken
            )
            return
        }
        guard let payload = pendingPairing, !isBusy else { return }
        isBusy = true
        defer { isBusy = false }
        let pairingClient = MacGatewayClient(
            addrs: payload.addrs, port: payload.port, fingerprint: payload.fp, token: nil, transport: pairingTransport
        )
        do {
            let wantsBootstrapSync = payload.bootstrap?.syncSupported == true
            let ephemeralKeyPair = wantsBootstrapSync ? try await Task.detached(priority: .userInitiated) {
                try IOSPairingBootstrapCrypto.generateEphemeralKeyPair()
            }.value : nil
            let response = try await pairingClient.pair(
                secret: payload.s,
                deviceName: UIDevice.current.name,
                requestBootstrapSync: wantsBootstrapSync,
                clientPublicJwk: ephemeralKeyPair?.publicJwk
            )
            guard !payload.id.isEmpty, response.gatewayId == payload.id else {
                throw IOSPairingBootstrapError.gatewayMismatch
            }
            guard !response.deviceId.isEmpty, !response.token.isEmpty else { throw MacGatewayError.invalidResponse }
            let tokenWriter = storeToken ?? saveToken
            let targetTokenKey = tokenStorageKey
            guard tokenWriter(targetTokenKey, response.token) else {
                notice = Notice(text: localized("无法把配对凭据写入钥匙串"), isError: true)
                return
            }
            let saved = MacGatewayConnection(
                gatewayId: response.gatewayId,
                name: response.gatewayName,
                addrs: payload.addrs,
                port: payload.port,
                fingerprint: payload.fp,
                deviceId: response.deviceId,
                role: endpointRole
            )
            let (epoch, identity) = persistenceCoordinator.advance(connection: saved)
            let targetDefaults = defaults
            nonisolated(unsafe) let sendableDefaults = targetDefaults
            let coordinator = persistenceCoordinator
            let targetConnectionKey = connectionStorageKey
            let savedData = try? JSONEncoder().encode(saved)
            targetDefaults.set(savedData, forKey: targetConnectionKey)
            Self.persistenceQueue.async {
                guard coordinator.canCommit(epoch: epoch, identity: identity) else { return }
                sendableDefaults.set(savedData, forKey: targetConnectionKey)
            }
            if endpointRole == .cloud {
                resetCloudSyncPairing(saved)
            }
            connection = saved
            let pairedClient = MacGatewayClient(
                addrs: saved.addrs, port: saved.port, fingerprint: saved.fingerprint, token: response.token, transport: pairingTransport
            )
            client = pairedClient
            if endpointRole == .cloud {
                deviceToolLoop.attach(transport: pairedClient)
                wirePeerDirectRuntimeIfNeeded()
                syncPeerDirectDomainFromCurrentConnection()
                initialCloudSoulSync?.cancel()
                initialCloudSoulSync = nil
                hasCheckedCloudSoulOnConnect = false
                bindCloudSoulStoreIfNeeded(soulStore ?? boundSoulStore ?? .shared)
            }
            loadPersistedCloudTasks()
            loadPersistedCloudDialogueState()
            if pendingPairing == payload { pendingPairing = nil }

            lastBootstrapSyncSummary = nil
            notice = nil
            do {
                var bootstrapSnapshot = response.bootstrap
                if bootstrapSnapshot == nil, wantsBootstrapSync {
                    bootstrapSnapshot = try await pairedClient.requestPairingBootstrapSync(clientPublicJwk: ephemeralKeyPair?.publicJwk)
                    guard self.client === pairedClient else { return }
                }
                if var bootstrapSnapshot {
                    if endpointRole != .cloud { bootstrapSnapshot.soul = nil }
                    let applied = try IOSPairingBootstrapImporter.apply(
                        snapshot: bootstrapSnapshot,
                        privateKey: ephemeralKeyPair?.privateKey,
                        gatewayId: response.gatewayId,
                        deviceId: response.deviceId,
                        sharedSettings: sharedSettings ?? boundSharedSettings,
                        soulStore: soulStore ?? boundSoulStore ?? .shared,
                        ruleStore: ruleStore ?? boundRuleStore
                    )
                    if endpointRole == .cloud, let remoteConfig = applied.remoteConfigSnapshot {
                        cloudConfig = remoteConfig
                    }
                    lastBootstrapSyncSummary = applied.summary
                    notice = Notice(text: applied.summary.summaryText, isError: false)
                }
            } catch {
                guard self.client === pairedClient else { return }
                notice = Notice(
                    text: localized("配对成功，但加密配置同步未完成：") + error.localizedDescription,
                    isError: true
                )
            }

            if pairingTransport == nil {
                startInitialCloudSoulSync()
                await enablePush()
                await refresh()
            }
        } catch {
            notice = Notice(text: error.localizedDescription, isError: true)
        }
    }

    func unpair(role: MacGatewayEndpointRole? = nil) async {
        let targetRole = role ?? endpointRole
        if targetRole != endpointRole {
            await slot(for: targetRole).unpair(role: targetRole)
            return
        }
        guard !isBusy else { return }
        isBusy = true
        defer { isBusy = false }
        // Best effort: if the gateway is unreachable the device stays listed there until `devices revoke`.
        // 401 means the gateway already dropped this device, which is the outcome we wanted.
        let pairing = connection
        let pairedClient = client
        var reachedGateway = pairedClient != nil
        do {
            try await pairedClient?.unpair()
        } catch MacGatewayError.unauthorized {
        } catch {
            reachedGateway = false
        }
        guard connection == pairing, client === pairedClient else { return }
        forget()
        let endpointName = endpointRole.displayName
        notice = reachedGateway ? nil : Notice(
            text: localized("已在本机取消配对。\(endpointName) 当前不可达，可在 \(endpointName) 上运行 amber-gateway devices revoke 移除此设备"),
            isError: false
        )
    }

    // MARK: - Status & control

    /// Refreshes both Cloud and Mac paired slots concurrently without blocking each other.
    func refreshAll() async {
        guard let macSlot else {
            await refresh()
            return
        }
        async let cloudRefresh: Void = refresh()
        async let macRefresh: Void = macSlot.refresh()
        _ = await (cloudRefresh, macRefresh)
    }

    func refresh(role: MacGatewayEndpointRole? = nil) async {
        let targetRole = role ?? endpointRole
        if targetRole != endpointRole {
            await slot(for: targetRole).refresh(role: targetRole)
            return
        }
        guard let client else { return }
        requestGeneration.status += 1
        let generation = requestGeneration.status
        do {
            let latest = try await client.status()
            guard self.client === client, generation == requestGeneration.status else { return }
            status = latest
            isReachable = true
            if endpointRole == .cloud {
                await initialCloudSoulSync?.value
                guard self.client === client else { return }
                let forceSoulPull = !hasCheckedCloudSoulOnConnect
                hasCheckedCloudSoulOnConnect = true
                await syncCloudSoulIfNeeded(
                    observedRevision: latest.soulRevision,
                    forcePull: forceSoulPull,
                    soulStore: boundSoulStore ?? .shared
                )
                chatSync.schedule(self)
                await syncCloudMemoryIfNeeded(
                    trigger: .statusHint,
                    observedRev: latest.memoryRev
                )
                await refreshCloudAgents()
                await refreshCloudConfig()
                await boundRuleStore.syncFromGateway(syncClient: client)
                _ = await pollCloudDialogueEvents()
                await refreshActiveCloudTasks()
                startCloudTaskPollingIfNeeded()
                startCloudDialoguePollingIfNeeded()
                await refreshSchedules()
                await refreshBoard()
                await syncDeviceContextOnRefresh()
                await refreshPendingCrossDeviceApprovals()
                await refreshIncomingHandoffs()
                await refreshPairedDevicesCapabilities()
            } else {
                _ = await pollCloudDialogueEvents()
                startCloudDialoguePollingIfNeeded()
                await refreshSchedules()
                await refreshBoard()
                await refreshPendingCrossDeviceApprovals()
                await refreshIncomingHandoffs()
            }
            if latest.device.pushRegistered {
                pushError = nil
            } else if let apnsToken {
                // The gateway lost the token (or an earlier upload failed while it was offline): report it again.
                await uploadPushToken(apnsToken)
            }
        } catch is CancellationError {
        } catch {
            guard self.client === client, generation == requestGeneration.status else { return }
            if !forgetIfRevoked(error, for: client) { isReachable = false }
        }
    }

    func setMonitored(_ session: MacGatewayStatus.Session, _ monitored: Bool) async {
        guard let client, let index = status?.sessions.firstIndex(where: { $0.key == session.key }) else { return }
        status?.sessions[index].monitored = monitored
        do {
            try await client.setMonitored(taskKey: session.key, monitored: monitored)
        } catch {
            guard self.client === client else { return }
            if let i = status?.sessions.firstIndex(where: { $0.key == session.key }) { status?.sessions[i].monitored = !monitored }
            if !forgetIfRevoked(error, for: client) { notice = Notice(text: error.localizedDescription, isError: true) }
        }
    }

    func sendTestPush() async {
        guard let client, !isSendingTestPush else { return }
        isSendingTestPush = true
        defer { isSendingTestPush = false }
        do {
            try await client.testPush()
            guard self.client === client else { return }
            notice = Notice(text: localized("测试推送已发出，锁屏后留意通知"), isError: false)
        } catch {
            guard self.client === client else { return }
            if !forgetIfRevoked(error, for: client) { notice = Notice(text: error.localizedDescription, isError: true) }
        }
    }

    /// Phone-side answer to an Amber run's tool call.
    /// Foreground in-app approval runs LocalAuthentication biometric verification before sending trusted headers;
    /// notification decisions never carry trusted headers and high-risk notification approvals open the App instead.
    @discardableResult
    func decide(
        sessionKey: String,
        toolCallId: String,
        allow: Bool,
        source: MacGatewayDecisionSource = .foregroundApp,
        role: MacGatewayEndpointRole? = nil,
        refreshAfterDecision: Bool = true
    ) async -> Bool {
        // Cloud orchestration owns amber:wi: keys. Legacy Cloud runs and Mac runs both use amber:<runId>.
        let role = role ?? (sessionKey.hasPrefix("amber:wi:") ? .cloud : nil)
        if let role, role != endpointRole {
            guard role == .mac, let macSlot else {
                notice = Notice(text: localized("审批所属终端已变化，请重新打开任务"), isError: true)
                return false
            }
            let delivered = await macSlot.decide(
                sessionKey: sessionKey,
                toolCallId: toolCallId,
                allow: allow,
                source: source,
                role: role,
                refreshAfterDecision: refreshAfterDecision
            )
            notice = macSlot.notice
            return delivered
        }
        if source == .notification {
            restorePairingIfNeeded()
            if role == nil { macSlot?.restorePairingIfNeeded() }
        }
        if role == nil, endpointRole == .cloud, let macSlot {
            let macOwnsApproval = macSlot.boardItems.contains {
                $0.approval?.sessionKey == sessionKey && $0.approval?.toolCallId == toolCallId
            } || (macSlot.status?.sessions.contains {
                $0.key == sessionKey && $0.pendingApproval?.toolCallId == toolCallId
            } ?? false)
            let cloudOwnsApproval = boardItems.contains {
                $0.approval?.sessionKey == sessionKey && $0.approval?.toolCallId == toolCallId
            } || (status?.sessions.contains {
                $0.key == sessionKey && $0.pendingApproval?.toolCallId == toolCallId
            } ?? false)
            if client != nil, macSlot.client != nil, macOwnsApproval == cloudOwnsApproval {
                notice = Notice(text: localized("无法确定审批所属终端，请在任务看板中核对"), isError: true)
                return false
            }
            if (macOwnsApproval && !cloudOwnsApproval) || (client == nil && macSlot.client != nil) {
                let delivered = await macSlot.decide(
                    sessionKey: sessionKey,
                    toolCallId: toolCallId,
                    allow: allow,
                    source: source,
                    role: .mac,
                    refreshAfterDecision: refreshAfterDecision
                )
                notice = macSlot.notice
                return delivered
            }
        }
        // Phase 2 D6: Foreground App with biometric verification may remotely approve Mac L3 (`requiresLocalApproval`).
        // Only block upfront if the server explicitly rejected this callId with HTTP 403 or if triggered from a notification.
        if allow, wasRejectedAsLocalOnly(sessionKey: sessionKey, toolCallId: toolCallId) {
            notice = Notice(text: localized("该操作需在目标设备确认"), isError: true)
            return false
        }
        if allow, source == .notification, isKnownHighRiskApproval(sessionKey: sessionKey, toolCallId: toolCallId) {
            notice = Notice(text: localized("高风险操作，请在 App 前台核对后批准"), isError: true)
            return false
        }
        guard let client else {
            notice = Notice(text: localized(endpointRole == .cloud ? "尚未配对 Amber · 云端" : "未与 Mac 配对"), isError: true)
            return false
        }
        guard decidingCalls.insert(toolCallId).inserted else { return false }
        defer { decidingCalls.remove(toolCallId) }

        let trustContext: MacGatewayDecisionTrustContext
        switch source {
        case .notification:
            trustContext = .untrustedNotification
        case .foregroundApp:
            if allow {
                let verification = await performSerializedBiometricForegroundVerification(
                    reason: localized("验证身份以批准远程工具调用"),
                    allowBiometricPrompt: true,
                    beforePrompt: {
                        self.client === client && !Task.isCancelled && !self.wasRejectedAsLocalOnly(sessionKey: sessionKey, toolCallId: toolCallId)
                    }
                )
                switch verification {
                case .verified:
                    break
                case .requiresForeground:
                    notice = Notice(text: localized("请在 App 前台核对后批准"), isError: true)
                    return false
                case .biometricFailed:
                    notice = Notice(text: localized("未通过生物识别验证，已取消批准"), isError: true)
                    return false
                case .foregroundNotRestored, .preconditionFailed:
                    notice = Notice(text: localized("前台或配对状态已变化，请重新核对批准"), isError: true)
                    return false
                }
                guard self.client === client, !Task.isCancelled else {
                    notice = Notice(text: localized("前台或配对状态已变化，请重新核对批准"), isError: true)
                    return false
                }
                guard !wasRejectedAsLocalOnly(sessionKey: sessionKey, toolCallId: toolCallId) else {
                    notice = Notice(text: localized("该操作需在目标设备确认"), isError: true)
                    return false
                }
                trustContext = .verifiedForegroundApp()
            } else {
                trustContext = .unverifiedForegroundApp
            }
        }

        do {
            try await client.decide(
                sessionKey: sessionKey,
                toolCallId: toolCallId,
                allow: allow,
                trustContext: trustContext
            )
            guard self.client === client else { return false }
            notice = Notice(text: localized(allow ? "已批准，等待任务继续" : "已拒绝这次调用"), isError: false)
            if refreshAfterDecision { await refresh() }
            return true
        } catch {
            guard self.client === client else { return false }
            if case MacGatewayError.localApprovalRequired = error {
                localOnlyCallsBySession[sessionKey, default: []].insert(toolCallId)
                notice = Notice(text: error.localizedDescription, isError: true)
            } else if case MacGatewayError.forbidden = error {
                notice = Notice(text: error.localizedDescription, isError: true)
            } else if !forgetIfRevoked(error, for: client) {
                notice = Notice(text: localized("暂时无法提交确认，请重试"), isError: true)
            }
            if refreshAfterDecision { await refresh() }
            return false
        }
    }

    func requiresLocalApprovalOnly(sessionKey: String, toolCallId: String) -> Bool {
        if wasRejectedAsLocalOnly(sessionKey: sessionKey, toolCallId: toolCallId) {
            return true
        }
        if boardItems.contains(where: {
            $0.approval?.sessionKey == sessionKey && $0.approval?.toolCallId == toolCallId && $0.approval?.requiresLocalApproval == true
        }) { return true }
        if let session = status?.sessions.first(where: { $0.key == sessionKey }),
           let pending = session.pendingApproval,
           pending.toolCallId == toolCallId {
            return pending.requiresLocalApproval
        }
        return false
    }

    func isKnownHighRiskApproval(sessionKey: String, toolCallId: String) -> Bool {
        if boardItems.contains(where: {
            guard let approval = $0.approval, approval.sessionKey == sessionKey, approval.toolCallId == toolCallId else { return false }
            return approval.highRisk || MacApprovalRiskTier.resolve(rawLevel: approval.riskLevel, highRisk: approval.highRisk, requiresLocalApproval: approval.requiresLocalApproval) == .l3
        }) { return true }
        if let session = status?.sessions.first(where: { $0.key == sessionKey }),
           let pending = session.pendingApproval, pending.toolCallId == toolCallId {
            return pending.highRisk || MacApprovalRiskTier.resolve(rawLevel: pending.riskLevel, highRisk: pending.highRisk, requiresLocalApproval: pending.requiresLocalApproval) == .l3
        }
        return false
    }

    // MARK: - Task board

    var needsYouCount: Int { needsYouItems.count + (macSlot?.needsYouItems.count ?? 0) }

    private func publishBoard() {
        let items = board ?? Self.fallbackBoard(sessions: status?.sessions ?? [])
        var changed = false
        if items != boardItems {
            boardItems = items
            changed = true
        }
        let needsYou = connection != nil && isReachable == true ? items.filter { $0.column == .needsYou } : []
        if needsYou != needsYouItems {
            needsYouItems = needsYou
            changed = true
        }
        if changed {
            notifyWatchRemoteStateChanged()
        }
    }

    func notifyWatchRemoteStateChanged() {
        NotificationCenter.default.post(name: .amberWatchRemoteStateDidChange, object: self)
    }

    func refreshBoard() async {
        guard let client else { return }
        requestGeneration.board += 1
        let generation = requestGeneration.board
        do {
            let latest = try await client.board()
            guard self.client === client, generation == requestGeneration.board else { return }
            board = latest
            boardError = nil
        } catch is CancellationError {
        } catch {
            guard self.client === client, generation == requestGeneration.board else { return }
            if forgetIfRevoked(error) { return }
            board = nil
            // Gateways older than the board answer 404 "not found".
            boardError = error as? MacGatewayError == .server("not found")
                ? localized("Mac 上的 amber-gateway 版本较旧，更新 Amber 后可查看定时任务和审批")
                : error.localizedDescription
        }
    }

    /// Claude Code / Codex sessions, plus Amber runs the gateway reports as waiting on a tool call (still answerable
    /// with `decide`). Schedules are unknown without Amber. Same grouping as the Mac's board.
    static func fallbackBoard(sessions: [MacGatewayStatus.Session]) -> [MacGatewayBoardItem] {
        let order = MacGatewayBoardItem.Column.allCases
        let approvals = sessions.compactMap { session -> MacGatewayBoardItem? in
            guard session.agent == "amber", let pending = session.pendingApproval else { return nil }
            return MacGatewayBoardItem(
                id: "run:\(session.key)", kind: .run, column: .needsYou, title: session.displayTitle,
                detail: IOSAppLocalization.string("等你确认", defaultValue: "等你确认") + " · " + pending.tool,
                updatedAt: session.updatedAt, scheduleId: nil, nextRunAt: nil, waitingForReply: false, failed: false,
                approval: .init(sessionKey: session.key, toolCallId: pending.toolCallId, tool: pending.tool,
                                detail: pending.detail, highRisk: pending.highRisk,
                                requiresLocalApproval: pending.requiresLocalApproval, summary: pending.summary,
                                diffPreview: pending.diffPreview, targetDeviceName: pending.targetDeviceName,
                                riskLevel: pending.riskLevel, workItemId: pending.workItemId,
                                conversationId: pending.conversationId ?? session.conversationId))
        }
        // Same rule as the Mac's board: sessions with no prompt have nothing to show but their directory name.
        let items = approvals + sessions.filter { $0.agent != "amber" && $0.agent != "run" }
            .filter { $0.summary != nil || $0.state == "waiting" }.map { session in
            let column: MacGatewayBoardItem.Column = switch session.state {
            case "waiting": .needsYou
            case "running", "stalled": .running
            default: .done
            }
            return MacGatewayBoardItem(
                id: "session:\(session.key)", kind: .agentSession, column: column, title: session.displayTitle,
                detail: fallbackDetail(session), updatedAt: session.updatedAt, scheduleId: nil, nextRunAt: nil,
                waitingForReply: session.state == "waiting" && session.waitReason != "permission",
                failed: session.abnormal, approval: nil)
        }
        return items.sorted { a, b in
            let (ai, bi) = (order.firstIndex(of: a.column) ?? 0, order.firstIndex(of: b.column) ?? 0)
            return ai != bi ? ai < bi : a.updatedAt > b.updatedAt
        }
    }

    private static func fallbackDetail(_ session: MacGatewayStatus.Session) -> String {
        let agent = switch session.agent {
        case "claude": "Claude Code"
        case "codex": "Codex"
        default: IOSAppLocalization.string("任务", defaultValue: "任务")
        }
        let state = switch session.state {
        case "running": "运行中"
        case "waiting": session.waitReason == "permission" ? "等你确认" : "等你回复"
        case "stalled": "可能卡住了"
        case "completed": "已完成"
        default: session.abnormal ? "意外中断" : "已停止"
        }
        return [agent, session.host, IOSAppLocalization.string(state, defaultValue: state)].compactMap { $0 }.joined(separator: " · ")
    }

    // MARK: - Amber scheduled tasks

    func refreshSchedules() async {
        guard let client else { return }
        requestGeneration.schedules += 1
        let generation = requestGeneration.schedules
        do {
            let latest = try await client.schedules()
            guard self.client === client, generation == requestGeneration.schedules else { return }
            schedules = latest
            schedulesError = nil
        } catch is CancellationError {
        } catch {
            guard self.client === client, generation == requestGeneration.schedules else { return }
            if forgetIfRevoked(error) { return }
            schedules = nil
            schedulesError = error.localizedDescription
        }
    }

    func setScheduleEnabled(_ schedule: MacGatewaySchedule, _ enabled: Bool) async {
        // Show the new position at once; the refresh after the call corrects it if the Mac refused.
        if let i = schedules?.firstIndex(where: { $0.id == schedule.id }) { schedules?[i].enabled = enabled }
        await scheduleAction(schedule.id) { try await $0.setScheduleEnabled(id: schedule.id, enabled: enabled) }
    }

    func runSchedule(_ schedule: MacGatewaySchedule) async {
        await scheduleAction(schedule.id, success: localized("已在 Mac 上开始运行")) { try await $0.runSchedule(id: schedule.id) }
    }

    /// Returns whether the Mac accepted the task; the sheet stays open on failure so nothing typed is lost.
    func createSchedule(_ draft: MacGatewayScheduleDraft) async -> String? {
        guard let client else { return localized("未与 Mac 配对") }
        do {
            try await client.createSchedule(draft)
            guard self.client === client else { return nil }
            notice = Notice(text: localized("已在 Mac 上创建定时任务"), isError: false)
            await refreshSchedules()
            await refreshBoard()
            return nil
        } catch {
            guard self.client === client else { return nil }
            if forgetIfRevoked(error, for: client) { return MacGatewayError.unauthorized.localizedDescription }
            return error.localizedDescription
        }
    }

    private func scheduleAction(_ id: String, success: String? = nil, _ body: (MacGatewayClient) async throws -> Void) async {
        guard let client, busySchedules.insert(id).inserted else { return }
        defer { busySchedules.remove(id) }
        do {
            try await body(client)
            guard self.client === client else { return }
            if let success { notice = Notice(text: success, isError: false) }
        } catch {
            guard self.client === client else { return }
            if !forgetIfRevoked(error, for: client) { notice = Notice(text: error.localizedDescription, isError: true) }
        }
        await refreshSchedules()
        await refreshBoard()
    }

    private var pushDisabledKey: String {
        "crossDevice.pushDisabled.\(connection?.gatewayId ?? "").\(connection?.deviceId ?? "")"
    }

    func enablePush() async {
        guard !isUnregisteringPush else { return }
        guard await IOSLocalNotificationService.shared.requestAuthorization() else {
            pushError = localized("通知权限未开启，请到系统设置 > Amber > 通知中开启")
            return
        }
        pushError = nil
        defaults.removeObject(forKey: pushDisabledKey)
        UIApplication.shared.registerForRemoteNotifications()
        if let apnsToken { await uploadPushToken(apnsToken) }
    }

    /// Phase 2 §2.3: Actively unregister this device's push token via `DELETE /v1/push-token`.
    @discardableResult
    func unregisterPushToken() async -> Bool {
        guard let client, !isUnregisteringPush else { return false }
        isUnregisteringPush = true
        defer { isUnregisteringPush = false }
        await pushRegistrationTask?.value
        guard self.client === client else { return false }
        do {
            try await client.unregisterPushToken()
            guard self.client === client else { return false }
            defaults.set(true, forKey: pushDisabledKey)
            pushError = nil
            if status?.device.pushRegistered == true {
                status?.device.pushRegistered = false
            }
            return true
        } catch {
            guard self.client === client else { return false }
            if !forgetIfRevoked(error, for: client) {
                pushError = error.localizedDescription
            }
            return false
        }
    }

    // MARK: - Private

    private func uploadPushToken(_ hex: String) async {
        guard let client, !isUnregisteringPush, !defaults.bool(forKey: pushDisabledKey) else { return }
        if let inFlight = pushRegistrationTask {
            await inFlight.value
            if self.client === client, apnsToken == hex, lastUploadedPushToken != hex {
                await uploadPushToken(hex)
            }
            return
        }
        let registration = Task { await registerPushToken(hex, client: client) }
        pushRegistrationTask = registration
        await registration.value
    }

    private func registerPushToken(_ hex: String, client: MacGatewayClient) async {
        defer { pushRegistrationTask = nil }
        guard self.client === client, !isUnregisteringPush, !defaults.bool(forKey: pushDisabledKey) else { return }
        do {
            try await client.registerPushToken(hex, environment: Self.apnsEnvironment)
            guard self.client === client else { return }
            lastUploadedPushToken = hex
            pushError = nil
            if status?.device.pushRegistered == false { status?.device.pushRegistered = true }
        } catch is CancellationError {
        } catch {
            guard self.client === client else { return }
            if !forgetIfRevoked(error, for: client) { pushError = error.localizedDescription }
        }
    }

    /// 401 means the Mac revoked this device: drop the pairing everywhere, with the same explanation.
    func forgetIfRevoked(_ error: Error, for expectedClient: MacGatewayClient? = nil) -> Bool {
        if let expectedClient, self.client !== expectedClient {
            return false
        }
        guard self.client != nil, case MacGatewayError.unauthorized = error else { return false }
        forget()
        notice = Notice(text: MacGatewayError.unauthorized.localizedDescription, isError: true)
        return true
    }

    private func resetCloudSyncPairing(_ pairing: MacGatewayConnection) {
        chatSync.stop()
        IOSCloudMemorySyncCoordinator.forStore(self).resetPairing(gatewayId: pairing.gatewayId, defaults: defaults)
        IOSMemoryPersistence.shared.localSyncDeviceId = nil
        let suffix = "\(pairing.gatewayId).\(pairing.deviceId)"
        for key in ["cloudChatSyncEnabled", "cloudFullMemorySyncEnabled", "cloudFullMemoryReconciled",
                    "cloudFullMemoryCursor", "chat.pending", "chat.cursor", "chat.backfilled"] {
            defaults.removeObject(forKey: "\(key).\(suffix)")
        }
    }

    private func forget() {
        if endpointRole == .cloud, let connection { resetCloudSyncPairing(connection) }
        stopCloudTaskPolling()
        let (epoch, _) = persistenceCoordinator.advance(connection: nil)
        dialogueFiles?.clear()
        resetCloudDialogueMemoryState()
        let targetTokenKey = tokenStorageKey
        let targetConnectionKey = connectionStorageKey
        let targetTasksKey = tasksStorageKey
        let targetDialogueKey = dialogueStorageKey
        if let data = defaults.data(forKey: Self.legacyConnectionKey),
           let legacy = try? JSONDecoder().decode(MacGatewayConnection.self, from: data),
           MacGatewayEndpointRole.inferMigrationRole(for: legacy) == endpointRole {
            defaults.removeObject(forKey: Self.legacyConnectionKey)
            deleteToken(Self.legacyTokenKey)
        }
        deleteToken(targetTokenKey)
        let targetDefaults = defaults
        targetDefaults.removeObject(forKey: targetConnectionKey)
        targetDefaults.removeObject(forKey: targetTasksKey)
        targetDefaults.removeObject(forKey: targetDialogueKey)
        nonisolated(unsafe) let sendableDefaults = targetDefaults
        let coordinator = persistenceCoordinator
        Self.persistenceQueue.async {
            guard coordinator.canCommit(epoch: epoch, identity: nil) else { return }
            sendableDefaults.removeObject(forKey: targetConnectionKey)
            sendableDefaults.removeObject(forKey: targetTasksKey)
            sendableDefaults.removeObject(forKey: targetDialogueKey)
        }
        let previousDomain = currentPeerDirectTrustDomain
        connection = nil
        client = nil
        if endpointRole == .cloud {
            peerDirectConnectionGeneration &+= 1
            peerDirectReadyDeviceIds = []
            peerDirectReadyPeersById = [:]
            peerDirectTrustedPeers = []
            peerDirectLocalIdentity = nil
            peerScreenPreviewController.clearAndRemoveBinding()
            deviceToolLoop.detach()
            if let previousDomain {
                Task { [weak self] in
                    await self?.peerDirectSessionManager.handleUnpairOrRevocation(domain: previousDomain)
                }
            }
        }
        relayInboxItems = []
        isRefreshingRelay = false
        relayError = nil
        pairedDevicesCapabilities = []
        status = nil
        schedules = nil
        schedulesError = nil
        board = nil
        boardError = nil
        cloudAgents = []
        cloudTasks = []
        busyCloudTaskIds = []
        terminalCloudTaskDetailRetryState.removeAll()
        localOnlyCallsBySession = [:]
        cloudConfig = nil
        cloudConfigReadIssue = nil
        cloudConfigLoading = false
        cloudImporting = false
        cloudImportKeyChanged = false
        lastBootstrapSyncSummary = nil
        pendingImportOperation = IOSCloudPendingOperation()
        cloudDialogueTransportState = .unknown
        initialCloudSoulSync?.cancel()
        initialCloudSoulSync = nil
        hasCheckedCloudSoulOnConnect = false
        if endpointRole == .cloud {
            (boundSoulStore ?? .shared).handleGatewayUnpaired()
            shareCalendarUpcomingEnabled = false
            unregisterCalendarChangedObserver()
            importantCalendarSeriesKeys = []
            shareRemindersDueEnabled = false
            shareWorkspaceArtifactsEnabled = false
            shareLiveDevicePresenceEnabled = false
            pendingDeviceContextRemoteDelete = false
            deviceContextMetadata = nil
            cloudDialogueEncodedBytes = 0
            targetDefaults.removeObject(forKey: Self.shareCalendarUpcomingKey)
            targetDefaults.removeObject(forKey: Self.importantCalendarSeriesKeysKey)
            targetDefaults.removeObject(forKey: Self.shareRemindersDueKey)
            targetDefaults.removeObject(forKey: Self.shareWorkspaceArtifactsKey)
            targetDefaults.removeObject(forKey: Self.shareLiveDevicePresenceKey)
            targetDefaults.removeObject(forKey: Self.pendingDeviceContextDeleteKey)
            targetDefaults.removeObject(forKey: Self.cloudDialogueLastViewedSeqKey)
            cloudDialogueLastViewedSeq = 0
        }
        isReachable = nil
        pushError = nil
    }

    func setDeviceToolAppActive(_ active: Bool) {
        guard endpointRole == .cloud else { return }
        deviceToolLoop.setAppActive(active)
        Task { [weak self] in
            guard let self else { return }
            await self.peerDirectSessionManager.setForegroundActive(active)
            if active {
                await self.deviceToolLoop.announcePeerDirectIdentityIfNeeded()
                await self.refreshPairedDevicesCapabilities()
            }
        }
    }

    func refreshRelayInbox(targetSelf: Bool = true, force: Bool = false) async {
        guard !Task.isCancelled, let client else { return }
        guard targetSelf else {
            _ = await loadRelayInbox(targetSelf: false)
            return
        }
        await CrossDeviceRefreshSingleFlight.shared.runVoid(.relayInbox, for: self, force: force) { [weak self] in
            guard let self, self.client === client else { return false }
            return await self.loadRelayInbox(targetSelf: true)
        }
    }

    private func loadRelayInbox(targetSelf: Bool) async -> Bool {
        guard !Task.isCancelled, let client else { return false }
        relayRefreshGeneration &+= 1
        let generation = relayRefreshGeneration
        isRefreshingRelay = true
        defer {
            if self.client === client, generation == relayRefreshGeneration { isRefreshingRelay = false }
        }
        do {
            let list = try await client.listRelayItems(since: 0, targetSelf: targetSelf)
            guard !Task.isCancelled, self.client === client, generation == relayRefreshGeneration else { return false }
            relayInboxItems = list.items.filter { !$0.isTaskAttachment }
            relayError = nil
            return true
        } catch {
            guard !Task.isCancelled, self.client === client, generation == relayRefreshGeneration,
                  !forgetIfRevoked(error, for: client) else { return false }
            relayError = error.localizedDescription
            return false
        }
    }

    struct DeviceRenameResult: Equatable {
        var ok: Bool
        var deviceId: String
        var name: String?
        var errorMessage: String?
    }

    func refreshPairedDevicesCapabilities() async {
        guard let client else { return }
        let syncGeneration = peerDirectConnectionGeneration
        let domain = currentPeerDirectTrustDomain
        do {
            let (list, peerDirectHeaderPresent) = try await client.fetchDeviceCapabilitiesWithPeerDirect(collabEnabled: collabEnabled)
            guard self.client === client, syncGeneration == peerDirectConnectionGeneration else { return }
            if pairedDevicesCapabilities != list {
                pairedDevicesCapabilities = list
            }
            if endpointRole == .cloud,
               let domain,
               let localId = peerDirectLocalIdentity {
                let outcome = peerDirectTrustStore.replaceFromAuthoritativeCloudSync(
                    domain: domain,
                    selfSpkiSha256: localId.spkiSha256,
                    snapshots: list,
                    peerDirectHeaderPresent: peerDirectHeaderPresent
                )
                if outcome.accepted {
                    if peerDirectTrustedPeers != outcome.trustedPeers {
                        peerDirectTrustedPeers = outcome.trustedPeers
                    }
                    if !outcome.removedPeerIds.isEmpty {
                        await peerDirectSessionManager.disconnectPeers(outcome.removedPeerIds)
                    }
                    if isApplicationForeground() {
                        await peerDirectSessionManager.setForegroundActive(true)
                        await peerDirectSessionManager.triggerImmediateDialIfNeeded()
                    }
                }
            }
        } catch {
            _ = forgetIfRevoked(error, for: client)
        }
    }

    // MARK: - Peer Direct v1 Unified Projection & Coordinator Wiring

    var currentPeerDirectTrustDomain: PeerDirectTrustDomain? {
        guard endpointRole == .cloud,
              let conn = connection,
              !conn.gatewayId.isEmpty,
              !conn.deviceId.isEmpty else { return nil }
        return PeerDirectTrustDomain(cloudInstanceId: conn.gatewayId, selfDeviceId: conn.deviceId)
    }

    /// Unified paired projection (§1 & §7): combines Cloud capability snapshots with trusted/directly-authenticated
    /// Peer Direct peers WITHOUT forging Cloud `live = true`.
    var effectivePairedDevicesCapabilities: [IOSPairedDeviceCapabilitiesSnapshot] {
        guard endpointRole == .cloud else { return pairedDevicesCapabilities }
        var byId: [String: IOSPairedDeviceCapabilitiesSnapshot] = [:]
        var orderedIds: [String] = []
        for snap in pairedDevicesCapabilities {
            if byId[snap.deviceId] == nil { orderedIds.append(snap.deviceId) }
            byId[snap.deviceId] = snap
        }
        // Merge trusted peers cached from authoritative Cloud sync when offline / before Cloud responds
        let directToolsUnion = PeerDirectExecutionArbiter.iosCallableTools.union([
            "device_wake", "android_virtual_screen_run", "android_virtual_screen_screenshot",
        ])
        for trusted in peerDirectTrustedPeers {
            let readyInfo = peerDirectReadyPeersById[trusted.deviceId]
            if var existing = byId[trusted.deviceId] {
                if let readyInfo {
                    // Preserve Cloud-only tools (e.g. screen.record) when Cloud is live and peer hasn't disabled all consents.
                    if existing.live && (!readyInfo.tools.isEmpty || !readyInfo.consent.isEmpty) {
                        let cloudOnlyTools = existing.tools.filter { !directToolsUnion.contains($0) && !readyInfo.tools.contains($0) }
                        existing.tools = readyInfo.tools + cloudOnlyTools
                        existing.consent.merge(readyInfo.consent) { _, new in new }
                    } else {
                        existing.tools = readyInfo.tools
                        existing.consent = readyInfo.consent
                    }
                }
                if existing.peerDirect == nil {
                    existing.peerDirect = PeerDirectIdentityInfo(v: 1, spkiSha256: trusted.spkiSha256)
                }
                byId[trusted.deviceId] = existing
            } else {
                orderedIds.append(trusted.deviceId)
                byId[trusted.deviceId] = IOSPairedDeviceCapabilitiesSnapshot(
                    deviceId: trusted.deviceId,
                    deviceName: readyInfo?.name ?? trusted.name,
                    platform: readyInfo?.platform.rawValue ?? trusted.platform,
                    protocol: "device-tool/1",
                    appVersion: "",
                    tools: readyInfo?.tools ?? trusted.tools,
                    consent: readyInfo?.consent ?? trusted.consent,
                    live: false, // §1: NEVER forge Cloud live
                    pushReachable: false,
                    updatedAtMs: trusted.updatedAtMs,
                    toolSpecs: trusted.toolSpecs,
                    lanAccel: nil,
                    peerDirect: PeerDirectIdentityInfo(v: 1, spkiSha256: trusted.spkiSha256)
                )
            }
        }
        return orderedIds.compactMap { byId[$0] }
    }

    func wirePeerDirectRuntimeIfNeeded() {
        guard endpointRole == .cloud, !peerDirectWired else { return }
        peerDirectWired = true

        deviceToolLoop.peerDirectIdentityProvider = { [weak self] in
            self?.peerDirectLocalIdentity?.identityInfo
        }
        deviceToolLoop.peerDirectDomainContextProvider = { [weak self] in
            guard let domain = self?.currentPeerDirectTrustDomain else { return nil }
            return (domain.storageKeySuffix, domain.selfDeviceId)
        }
        deviceToolLoop.onConsentChanged = { [weak self] in
            guard let self else { return }
            Task {
                await self.peerDirectSessionManager.refreshAfterConsentChange()
            }
        }

        peerScreenPreviewController.configureHandlers(
            sendControlFrame: { [weak self] peerId, frame in
                guard let self, let session = await self.peerDirectSessionManager.readySession(for: peerId) else { return }
                try? await session.sendText(frame)
            },
            sendStopRunCommand: { [weak self] targetDeviceId, runId, conversationId in
                guard let self, !runId.isEmpty else { return false }
                let result = await self.invokeRemoteDeviceCall(
                    deviceId: targetDeviceId,
                    tool: "android_virtual_screen_run",
                    arguments: ["action": .string("stop"), "runId": .string(runId)],
                    waitSeconds: 15,
                    conversationId: conversationId
                )
                if case .success(let resp) = result {
                    return resp.status == "completed"
                }
                return false
            },
            isPeerReadyWithScreen: { [weak self] peerId in
                guard let self, let info = await self.peerDirectSessionManager.readyPeerInfo(for: peerId) else { return false }
                return info.features.contains(.screen)
            }
        )

        Task { [weak self] in
            guard let self else { return }
            await self.peerDirectTransferManager.setCallbacks(
                onFileCommitted: { [weak self] receipt in
                    await self?.handlePeerDirectFileCommitted(receipt)
                },
                onScreenshotCommitted: { _ in },
                inboundAuthorizationCheck: { [weak self] senderDeviceId, initFrame in
                    await self?.isPeerDirectInboundTransferAuthorized(senderDeviceId: senderDeviceId, initFrame: initFrame) ?? false
                }
            )
            await self.peerDirectSessionManager.setCallbacks(
                localCapabilitiesProvider: { [weak self] in
                    await MainActor.run { [weak self] in
                        guard let self else {
                            return PeerDirectLocalCapabilities(name: "iPhone", tools: [], consent: [:])
                        }
                        let payload = self.deviceToolLoop.executor.buildCapabilitiesPayload(
                            appVersion: (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "1.0"
                        )
                        let hasAnyConsent = self.deviceToolConsent.anyEnabled
                        let enabledTools: [String] = hasAnyConsent
                            ? payload.tools.filter { tool in
                                guard let key = IOSDeviceToolExecutor.consentKey(for: tool) else { return false }
                                return payload.consent[key] == true
                            }
                            : []
                        return PeerDirectLocalCapabilities(
                            name: UIDevice.current.name,
                            platform: .ios,
                            features: [.rpc, .transfer],
                            tools: enabledTools,
                            consent: hasAnyConsent ? payload.consent : [:]
                        )
                    }
                },
                onReadyPeersChanged: { [weak self] readyIds, readyInfos in
                    await MainActor.run { [weak self] in
                        guard let self else { return }
                        let previous = self.peerDirectReadyPeersById
                        if self.peerDirectReadyDeviceIds != readyIds {
                            self.peerDirectReadyDeviceIds = readyIds
                        }
                        if self.peerDirectReadyPeersById != readyInfos {
                            self.peerDirectReadyPeersById = readyInfos
                        }
                        for (peerId, info) in readyInfos where previous[peerId] != info {
                            Task {
                                await self.peerScreenPreviewController.handlePeerReconnected(
                                    peerId,
                                    supportsScreen: info.features.contains(.screen)
                                )
                            }
                        }
                    }
                },
                onInboundTextFrame: { [weak self] frame, peerInfo, session in
                    await self?.handlePeerDirectInboundTextFrame(frame, from: peerInfo, session: session)
                },
                onInboundBinaryFrame: { [weak self] frame, peerInfo, session in
                    await self?.handlePeerDirectInboundBinaryFrame(frame, from: peerInfo, session: session)
                },
                onPeerDisconnected: { [weak self] peerId in
                    guard let self else { return }
                    await self.peerDirectRouter.handlePeerDisconnected(peerId)
                    await self.peerDirectTransferManager.handlePeerDisconnected(peerDeviceId: peerId)
                    await MainActor.run {
                        self.peerScreenPreviewController.handlePeerDisconnected(peerId)
                    }
                }
            )
        }
    }

    func syncPeerDirectDomainFromCurrentConnection() {
        guard endpointRole == .cloud else { return }
        peerDirectConnectionGeneration &+= 1
        let gen = peerDirectConnectionGeneration
        let domain = currentPeerDirectTrustDomain
        if let domain {
            peerDirectTrustedPeers = peerDirectTrustStore.trustedPeers(for: domain)
            peerDirectLocalIdentity = try? peerDirectIdentityStore.loadOrCreateIdentity(for: domain)
        } else {
            peerDirectTrustedPeers = []
            peerDirectLocalIdentity = nil
        }
        let isActive = isApplicationForeground()
        Task { [weak self] in
            guard let self else { return }
            _ = await self.peerDirectSessionManager.configure(domain: domain)
            await self.peerDirectRouter.setActiveDomainKey(domain?.storageKeySuffix ?? "")
            await self.peerDirectSessionManager.setForegroundActive(isActive && domain != nil)
            guard self.peerDirectConnectionGeneration == gen else { return }
            if isActive && domain != nil {
                await self.deviceToolLoop.announcePeerDirectIdentityIfNeeded()
                await self.refreshPairedDevicesCapabilities()
            }
        }
    }

    private func isPeerDirectInboundTransferAuthorized(
        senderDeviceId: String,
        initFrame: PeerDirectTransferInitFrame
    ) async -> Bool {
        guard let domain = currentPeerDirectTrustDomain else { return false }
        guard peerDirectTrustStore.peer(forDeviceId: senderDeviceId, in: domain) != nil else { return false }
        if initFrame.kind == .screenshot {
            guard let id = initFrame.invocationId else { return false }
            return await peerDirectRouter.acceptsScreenshot(invocationId: id, fromPeer: senderDeviceId)
        }
        return true
    }

    private func handlePeerDirectFileCommitted(_ receipt: PeerDirectTransferReceipt) async {
        let senderName = effectivePairedDevicesCapabilities
            .first(where: { $0.deviceId == receipt.senderDeviceId })?.deviceName ?? "其他设备"
        let card = CrossDeviceCard(
            kind: .file,
            cardId: "file:in:peer:\(receipt.transferId)",
            sourceDeviceId: receipt.senderDeviceId,
            sourceDeviceName: senderName,
            title: receipt.filename,
            status: .done,
            createdAt: receipt.committedAtMs,
            payload: CrossDeviceCardPayload(
                name: receipt.filename,
                mimeType: receipt.mimeType,
                sizeBytes: receipt.sizeBytes,
                relayId: nil,
                localPath: receipt.localPath
            )
        )
        if let inserter = activeCrossDeviceCardInserter {
            _ = await inserter(card, nil)
        }
    }

    private func handlePeerDirectInboundTextFrame(
        _ frame: PeerDirectTextFrame,
        from peerInfo: PeerDirectAuthenticatedPeerInfo,
        session: PeerDirectSession
    ) async {
        guard let domain = currentPeerDirectTrustDomain, domain == session.localIdentity.domain,
              peerDirectTrustStore.peer(forDeviceId: peerInfo.deviceId, in: domain)?.spkiSha256 == peerInfo.spkiSha256 else { return }
        let domainKey = domain.storageKeySuffix
        switch frame {
        case .rpcRequest(let req):
            // Keep the read loop available for transfer ACKs and heartbeats during execution.
            Task { [weak self] in
                guard let self, self.currentPeerDirectTrustDomain == domain else { return }
                await self.handleInboundDirectRPCRequest(req, from: peerInfo, session: session)
            }
        case .rpcProgress(let prog):
            await peerDirectRouter.handleInboundProgress(prog, fromPeer: peerInfo.deviceId)
        case .rpcResponse(let resp):
            await peerDirectRouter.handleInboundResponse(resp, fromPeer: peerInfo.deviceId)
        case .screenUnsubscribe(let unsub):
            peerScreenPreviewController.handleInboundUnsubscribe(unsub, fromPeer: peerInfo.deviceId)
        case .transferInit(let initFrame):
            let reply = await peerDirectTransferManager.handleInboundInit(
                initFrame,
                senderDeviceId: peerInfo.deviceId,
                domainKey: domainKey
            )
            try? await session.sendText(reply)
        case .transferAck(let ack):
            await peerDirectTransferManager.handleInboundAck(ack, fromPeer: peerInfo.deviceId)
        case .transferCommit(let commit):
            let reply = await peerDirectTransferManager.handleInboundCommit(
                commit,
                senderDeviceId: peerInfo.deviceId,
                domainKey: domainKey
            )
            try? await session.sendText(reply)
        case .transferCancel(let cancel):
            await peerDirectTransferManager.handleInboundCancel(cancel, fromPeer: peerInfo.deviceId)
        case .screenSubscribe(let sub):
            // iOS does not publish Android virtual screen streams (§6)
            try? await session.sendText(.screenUnsubscribe(PeerDirectScreenUnsubscribeFrame(streamId: sub.streamId, reason: .unavailable)))
        default:
            break
        }
    }

    private func handlePeerDirectInboundBinaryFrame(
        _ frame: PeerDirectBinaryFrame,
        from peerInfo: PeerDirectAuthenticatedPeerInfo,
        session: PeerDirectSession
    ) async {
        guard let domain = currentPeerDirectTrustDomain, domain == session.localIdentity.domain,
              peerDirectTrustStore.peer(forDeviceId: peerInfo.deviceId, in: domain)?.spkiSha256 == peerInfo.spkiSha256 else { return }
        switch frame.kind {
        case .screenFrame:
            peerScreenPreviewController.handleInboundBinaryFrame(frame, fromPeer: peerInfo.deviceId)
        case .transferChunk:
            let reply = await peerDirectTransferManager.handleInboundChunk(frame, senderDeviceId: peerInfo.deviceId)
            try? await session.sendText(reply)
        }
    }

    private func handleInboundDirectRPCRequest(
        _ req: PeerDirectRPCRequestFrame,
        from peerInfo: PeerDirectAuthenticatedPeerInfo,
        session: PeerDirectSession
    ) async {
        let convertedArgs = req.request.arguments.mapValues { IOSDeviceToolJSONValue.from(jsonObject: $0.foundationObject) }
        let callItem = IOSDeviceCallItem(
            callId: req.invocationId,
            tool: req.request.tool,
            args: convertedArgs,
            deadlineAt: req.deadlineAt,
            invocationId: req.invocationId,
            requesterDeviceId: peerInfo.deviceId
        )
        let payload = await deviceToolLoop.executeUnified(
            callItem,
            relayTransport: nil,
            onAccepted: {
                try? await session.sendText(.rpcProgress(PeerDirectRPCProgressFrame(
                    invocationId: req.invocationId,
                    stage: .accepted,
                    runId: nil
                )))
            }
        )
        var clientResponse = PeerDirectExecutionArbiter.mapToClientResponse(
            invocationId: req.invocationId,
            payload: payload
        )
        var screenshotTransferId: String? = nil

        // §4.2 & §4.4: For direct `screen.snapshot`, deliver JPEG bytes over binary transfer instead of inline Base64.
        if req.request.tool == "screen.snapshot",
           clientResponse.status == "completed",
           var resultObj = clientResponse.result?.objectValue {
            if let jpegData = payload.screenshotJPEG, let source = try? PeerDirectDataByteSource(data: jpegData) {
                screenshotTransferId = try? await peerDirectTransferManager.sendTransfer(
                    peerDeviceId: peerInfo.deviceId, kind: .screenshot, filename: "amber-screen.jpg",
                    mimeType: "image/jpeg", source: source, invocationId: req.invocationId,
                    sendText: { f in try await session.sendText(f) },
                    sendBinary: { b in try await session.sendBinary(b) }
                )
            }
            if screenshotTransferId == nil {
                resultObj["imageUnavailable"] = .bool(true)
                resultObj["message"] = .string("画面未送达")
                clientResponse.result = .object(resultObj)
            }
        }

        try? await session.sendText(.rpcResponse(PeerDirectRPCResponseFrame(
            invocationId: req.invocationId,
            response: clientResponse,
            transferId: screenshotTransferId
        )))
    }

    @discardableResult
    func renameDevice(deviceId: String, name: String) async -> DeviceRenameResult {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= MacGatewayClient.maxDeviceNameLength else {
            return DeviceRenameResult(
                ok: false,
                deviceId: deviceId,
                name: nil,
                errorMessage: localized("设备名称需为 1 到 64 个字符")
            )
        }
        guard let client else {
            return DeviceRenameResult(
                ok: false,
                deviceId: deviceId,
                name: nil,
                errorMessage: localized("请先连接 Amber 云端后再重命名设备")
            )
        }
        do {
            let response = try await client.renameDevice(deviceId: deviceId, name: trimmed)
            guard self.client === client else {
                return DeviceRenameResult(
                    ok: false,
                    deviceId: deviceId,
                    name: nil,
                    errorMessage: localized("云端连接已切换，请重试")
                )
            }
            let sanitized = response.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let effectiveName = sanitized.isEmpty ? trimmed : sanitized
            if let idx = pairedDevicesCapabilities.firstIndex(where: { $0.deviceId == deviceId }) {
                var updated = pairedDevicesCapabilities
                updated[idx].deviceName = effectiveName
                if updated != pairedDevicesCapabilities {
                    pairedDevicesCapabilities = updated
                }
            }
            if status?.device.id == deviceId {
                status?.device.name = effectiveName
            }
            await refreshPairedDevicesCapabilities()
            return DeviceRenameResult(ok: true, deviceId: deviceId, name: effectiveName, errorMessage: nil)
        } catch {
            guard self.client === client else {
                return DeviceRenameResult(
                    ok: false,
                    deviceId: deviceId,
                    name: nil,
                    errorMessage: localized("云端连接已切换，请重试")
                )
            }
            let revoked = forgetIfRevoked(error, for: client)
            let message = Self.userFacingRenameDeviceErrorMessage(for: error, revoked: revoked)
            return DeviceRenameResult(ok: false, deviceId: deviceId, name: nil, errorMessage: message)
        }
    }

    static func userFacingRenameDeviceErrorMessage(for error: Error, revoked: Bool = false) -> String {
        if revoked {
            return macGatewayL("当前设备登录状态已失效，请重新配对后再试")
        }
        if let gatewayError = error as? MacGatewayError {
            switch gatewayError {
            case .unauthorized:
                return macGatewayL("当前设备登录状态已失效，请重新配对后再试")
            case .notFound:
                return macGatewayL("未找到该设备或当前云端暂不支持重命名")
            case .unreachable:
                return macGatewayL("暂时无法连接 Amber 云端，请检查网络后重试")
            case .certificateMismatch:
                return macGatewayL("云端连接验证异常，请重新配对后再试")
            case .forbidden, .localApprovalRequired:
                return macGatewayL("暂无权限修改该设备名称")
            case .conflict, .server, .invalidResponse, .dialogueAttachmentsUnsupported:
                return macGatewayL("重命名设备失败，请稍后重试")
            }
        }
        return macGatewayL("重命名设备失败，请稍后重试")
    }

    func sendClipboardToRelay(targetPlatform: String? = nil, targetDeviceId: String? = nil) async {
        guard let client else {
            notice = Notice(text: localized("请先完成配对"), isError: true)
            return
        }
        let text = UIPasteboard.general.string ?? ""
        guard !text.isEmpty else {
            notice = Notice(text: localized("当前剪贴板为空"), isError: true)
            return
        }
        do {
            let meta = try await client.createRelayItem(
                IOSRelayItemCreateRequest(
                    kind: "clipboard",
                    targetDeviceId: targetDeviceId,
                    targetPlatform: targetPlatform,
                    mimeType: "text/plain",
                    text: text,
                    ttlSeconds: 900
                )
            )
            guard self.client === client else { return }
            notice = Notice(text: localized("已发送到跨端接力（\(meta.byteSize) 字节，15 分钟内有效）"), isError: false)
            await refreshRelayInbox(targetSelf: false)
        } catch {
            guard self.client === client, !forgetIfRevoked(error, for: client) else { return }
            notice = Notice(text: localized("发送失败：\(error.localizedDescription)"), isError: true)
        }
    }

    func receiveRelayItemToClipboard(id: String) async {
        guard let client else { return }
        do {
            let full = try await client.getRelayItem(id: id)
            guard self.client === client else { return }
            if let text = full.text, full.dataBase64 == nil || full.kind == "clipboard" {
                UIPasteboard.general.string = text
                notice = Notice(text: localized("已复制到本机剪贴板"), isError: false)
            } else if let b64 = full.dataBase64, let data = Data(base64Encoded: b64),
                      data.count <= MacGatewayClient.relayMaxDecodedBytes {
                let name = full.filename?.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last.map(String.init)
                let filename = name.flatMap { $0 == "." || $0 == ".." || $0.utf8.contains(0) ? nil : $0 } ?? "amber-drop"
                let dir = FileManager.default.temporaryDirectory
                    .appendingPathComponent("AmberDrop", isDirectory: true)
                    .appendingPathComponent(UUID().uuidString, isDirectory: true)
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                let fileURL = dir.appendingPathComponent(filename)
                try data.write(to: fileURL, options: .atomic)
                notice = Notice(text: localized("已保存接收文件：\(fileURL.lastPathComponent)"), isError: false)
            } else {
                throw MacGatewayError.invalidResponse
            }
        } catch {
            guard self.client === client, !forgetIfRevoked(error, for: client) else { return }
            notice = Notice(text: localized("接收失败：\(error.localizedDescription)"), isError: true)
        }
    }

    func deleteRelayItem(id: String) async {
        guard let client else { return }
        do {
            _ = try await client.deleteRelayItem(id: id)
            guard self.client === client else { return }
            relayInboxItems.removeAll { $0.id == id }
        } catch {
            guard self.client === client, !forgetIfRevoked(error, for: client) else { return }
            relayError = error.localizedDescription
        }
    }

    enum BiometricForegroundVerificationOutcome: Equatable {
        case verified
        case requiresForeground
        case biometricFailed
        case foregroundNotRestored
        case preconditionFailed
    }

    @MainActor
    private final class BiometricForegroundWaiter {
        private var delay: Task<Void, Error>?
        private(set) var interrupted = false

        func signal(interrupted: Bool) {
            // Keep a real background transition even if the app returns before this task resumes.
            if interrupted { self.interrupted = true }
            delay?.cancel()
        }

        func wait(nanoseconds: UInt64) async {
            let sleep = Task { try await Task.sleep(nanoseconds: nanoseconds) }
            delay = sleep
            await withTaskCancellationHandler {
                _ = await sleep.result
            } onCancel: {
                sleep.cancel()
            }
            delay = nil
        }
    }

    /// 串行执行高危审批的生物识别 + 前台恢复校验，防止多张审批卡并发拉起 Face ID 互相把 App 留在 `.inactive`。
    /// 若 App 处于 `.background` 或在无进行中生物识别弹窗时非前台，立即拒绝且不弹出生物识别。
    func performSerializedBiometricForegroundVerification(
        reason: String,
        allowBiometricPrompt: Bool,
        beforePrompt: (@MainActor () -> Bool)? = nil
    ) async -> BiometricForegroundVerificationOutcome {
        guard allowBiometricPrompt else { return .requiresForeground }
        guard !isApplicationInBackground() else { return .requiresForeground }
        let queuedBehindPeer = biometricApprovalGate.isActive
        if !queuedBehindPeer && !isApplicationForeground() {
            return .requiresForeground
        }
        let waiter = BiometricForegroundWaiter()
        let center = NotificationCenter.default
        let names = [
            UIApplication.didBecomeActiveNotification, UIScene.didActivateNotification,
            UIApplication.didEnterBackgroundNotification, UIScene.didEnterBackgroundNotification,
            UIApplication.protectedDataWillBecomeUnavailableNotification
        ]
        let tokens = names.map { name in
            center.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated {
                    // A single window can leave the foreground while another remains active.
                    waiter.signal(interrupted: name == UIApplication.didEnterBackgroundNotification
                        || name == UIApplication.protectedDataWillBecomeUnavailableNotification
                        || self.isApplicationInBackground())
                }
            }
        }
        defer { tokens.forEach(center.removeObserver) }
        return await biometricApprovalGate.withExclusiveAccess {
            guard !Task.isCancelled, beforePrompt?() ?? true else {
                return .preconditionFailed
            }
            guard !waiter.interrupted, !isApplicationInBackground() else {
                return .requiresForeground
            }
            if !isApplicationForeground() {
                guard queuedBehindPeer else {
                    return .requiresForeground
                }
                let restored = await waitForApplicationForegroundAfterBiometric(waiter)
                guard restored else {
                    return .requiresForeground
                }
                guard !Task.isCancelled, beforePrompt?() ?? true else {
                    return .preconditionFailed
                }
            }
            let verified = await biometricAuthenticator.verifyForegroundApproval(reason: reason)
            guard verified else {
                return .biometricFailed
            }
            let foregroundRestored = await waitForApplicationForegroundAfterBiometric(waiter)
            guard foregroundRestored else {
                return .foregroundNotRestored
            }
            return .verified
        } ?? .preconditionFailed
    }

    /// Face ID / Touch ID 弹窗收起瞬间，`UIApplication.applicationState` 会短暂处于 `.inactive`
    /// （尚未触发 `didBecomeActive`）。在窗口内同时监听系统前台/后台通知与轮询等待恢复 `.active`，
    /// 一旦检测到真正进入 `.background` 立即拒绝，既修复真机验证通过被误拦，又不放松后台安全边界。
    private func waitForApplicationForegroundAfterBiometric(
        _ waiter: BiometricForegroundWaiter,
        maxWaitNanoseconds: UInt64 = 4_000_000_000,
        pollIntervalNanoseconds: UInt64 = 25_000_000
    ) async -> Bool {
        let deadline = DispatchTime.now().uptimeNanoseconds &+ maxWaitNanoseconds
        while !Task.isCancelled && !waiter.interrupted && !isApplicationInBackground() {
            if isApplicationForeground() { return true }
            let now = DispatchTime.now().uptimeNanoseconds
            guard now < deadline else { return false }
            await waiter.wait(nanoseconds: min(pollIntervalNanoseconds, deadline - now))
        }
        return false
    }

    func localized(_ key: String) -> String {
        IOSAppLocalization.string(key, defaultValue: key)
    }
}
