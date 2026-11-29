import Foundation
import Network
import os
@preconcurrency import Shared

private let iosMemorySyncLogger = Logger(subsystem: "app.amber.ios", category: "IOSMemorySync")

// MARK: - C-MEM-V1 Wire Models

struct IOSCloudSyncMemory: Codable, Equatable, Sendable {
    var uid: String
    var rev: Int64
    var scope: String
    var kind: String
    var content: String
    var pinned: Bool
    var archived: Bool
    var deleted: Bool
    var expiresAt: Int64?
    var confidence: Double
    var createdAtMs: Int64
    var updatedAtMs: Int64
    var originDeviceId: String

    init(
        uid: String,
        rev: Int64 = 0,
        scope: String,
        kind: String,
        content: String,
        pinned: Bool = false,
        archived: Bool = false,
        deleted: Bool = false,
        expiresAt: Int64? = nil,
        confidence: Double = 1.0,
        createdAtMs: Int64 = 0,
        updatedAtMs: Int64 = 0,
        originDeviceId: String = ""
    ) {
        self.uid = uid
        self.rev = rev
        self.scope = scope
        self.kind = kind
        self.content = content
        self.pinned = pinned
        self.archived = archived
        self.deleted = deleted
        self.expiresAt = expiresAt
        self.confidence = confidence
        self.createdAtMs = createdAtMs
        self.updatedAtMs = updatedAtMs
        self.originDeviceId = originDeviceId
    }

    private enum CodingKeys: String, CodingKey {
        case uid, rev, scope, kind, content, pinned, archived, deleted
        case expiresAt, confidence, createdAtMs, updatedAtMs, originDeviceId
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        uid = try c.decode(String.self, forKey: .uid)
        rev = try c.decodeIfPresent(Int64.self, forKey: .rev) ?? 0
        scope = try c.decodeIfPresent(String.self, forKey: .scope) ?? "long_term"
        kind = try c.decodeIfPresent(String.self, forKey: .kind) ?? "note"
        content = try c.decodeIfPresent(String.self, forKey: .content) ?? ""
        pinned = try c.decodeIfPresent(Bool.self, forKey: .pinned) ?? false
        archived = try c.decodeIfPresent(Bool.self, forKey: .archived) ?? false
        deleted = try c.decodeIfPresent(Bool.self, forKey: .deleted) ?? false
        expiresAt = try c.decodeIfPresent(Int64.self, forKey: .expiresAt)
        confidence = try c.decodeIfPresent(Double.self, forKey: .confidence) ?? 1.0
        createdAtMs = try c.decodeIfPresent(Int64.self, forKey: .createdAtMs) ?? 0
        updatedAtMs = try c.decodeIfPresent(Int64.self, forKey: .updatedAtMs) ?? createdAtMs
        originDeviceId = try c.decodeIfPresent(String.self, forKey: .originDeviceId) ?? ""
    }
}

struct IOSCloudMemoryChangesResponse: Codable, Equatable, Sendable {
    var items: [IOSCloudSyncMemory]
    var nextRev: Int64
    var hasMore: Bool
    var resetRequired: Bool

    init(items: [IOSCloudSyncMemory], nextRev: Int64, hasMore: Bool, resetRequired: Bool = false) {
        self.items = items
        self.nextRev = nextRev
        self.hasMore = hasMore
        self.resetRequired = resetRequired
    }

    private enum CodingKeys: String, CodingKey {
        case items, nextRev, hasMore, resetRequired
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        items = try c.decodeIfPresent([IOSCloudSyncMemory].self, forKey: .items) ?? []
        nextRev = try c.decodeIfPresent(Int64.self, forKey: .nextRev) ?? 0
        hasMore = try c.decodeIfPresent(Bool.self, forKey: .hasMore) ?? false
        resetRequired = try c.decodeIfPresent(Bool.self, forKey: .resetRequired) ?? false
    }
}

struct IOSCloudMemoryBatchOp: Codable, Equatable, Sendable {
    var opId: String
    var uid: String
    var baseRev: Int64
    var op: String
    var record: IOSCloudSyncMemory?
}

struct IOSCloudMemoryBatchRequest: Codable, Equatable, Sendable {
    var ops: [IOSCloudMemoryBatchOp]
}

struct IOSCloudMemoryBatchOpResult: Codable, Equatable, Sendable {
    var opId: String
    var uid: String
    var status: String
    var rev: Int64
    var canonicalUid: String?
    var current: IOSCloudSyncMemory?
    var reason: String?
}

struct IOSCloudMemoryBatchResponse: Codable, Equatable, Sendable {
    var results: [IOSCloudMemoryBatchOpResult]
    var memoryRev: Int64
}

// MARK: - Gateway Client Endpoints

extension MacGatewayClient {
    func fetchCloudMemoryChanges(since: Int64, limit: Int = 200) async throws -> IOSCloudMemoryChangesResponse {
        let safeSince = max(0, since)
        let clampedLimit = min(max(1, limit), 200)
        return try decode(await sendData("GET", "/v2/memory/changes?since=\(safeSince)&limit=\(clampedLimit)"))
    }

    func pushCloudMemoryBatch(_ request: IOSCloudMemoryBatchRequest) async throws -> IOSCloudMemoryBatchResponse {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let bodyData = try encoder.encode(request)
        return try decode(await sendData("POST", "/v2/memory/batch", bodyData: bodyData))
    }
}

// MARK: - Serial C-MEM-V1 Sync Coordinator

enum IOSMemorySyncTrigger: String, Sendable {
    case launch
    case foreground
    case networkRecovery
    case statusHint
    case dialogueHint
    case localMutation
    case manualRefresh
    case toggleEnabled
}

@MainActor
final class IOSCloudMemorySyncCoordinator {
    static let maxBatchOps = 50
    static let maxBatchBytes = 128 * 1024
    static let globalEnabledKey = "ios.cloudMemorySync.enabled"

    private static var registry: [ObjectIdentifier: WeakBox] = [:]

    private struct WeakBox {
        weak var owner: MacGatewayStore?
        let coordinator: IOSCloudMemorySyncCoordinator
    }

    static func forStore(_ store: MacGatewayStore) -> IOSCloudMemorySyncCoordinator {
        registry = registry.filter { $0.value.owner != nil }
        let key = ObjectIdentifier(store)
        if let existing = registry[key] {
            return existing.coordinator
        }
        let isTestHost = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        let created = IOSCloudMemorySyncCoordinator(enableNetworkMonitor: !isTestHost, store: store)
        registry[key] = WeakBox(owner: store, coordinator: created)
        return created
    }

    var debounceDuration: Duration = .seconds(3)
    private var isLocked = false
    private var lockWaiters: [CheckedContinuation<Void, Never>] = []
    private var debounceTask: Task<Void, Never>?
    private var pathMonitor: NWPathMonitor?
    private var wasNetworkUnavailable = false
    private weak var observedStore: MacGatewayStore?
    private weak var boundPersistence: IOSMemoryPersistence?
    private(set) var lastSyncError: String?

    init(enableNetworkMonitor: Bool = false, store: MacGatewayStore? = nil) {
        self.observedStore = store
        if enableNetworkMonitor {
            startNetworkMonitor()
        }
    }

    deinit {
        pathMonitor?.cancel()
    }

    func bindPersistence(_ persistence: IOSMemoryPersistence, store: MacGatewayStore) {
        self.observedStore = store
        self.boundPersistence = persistence
        persistence.onLocalSyncableMutation = { [weak self, weak store, weak persistence] in
            guard let self, let store, let persistence else { return }
            self.scheduleDebouncedSync(gatewayStore: store, persistence: persistence)
        }
    }

    func isMemorySyncEnabled(defaults: UserDefaults, gatewayId: String?) -> Bool {
        if let gatewayId, !gatewayId.isEmpty,
           let explicit = defaults.object(forKey: Self.enabledKey(for: gatewayId)) as? Bool
        {
            return explicit
        }
        return defaults.object(forKey: Self.globalEnabledKey) as? Bool ?? true
    }

    func setMemorySyncEnabled(_ enabled: Bool, defaults: UserDefaults, gatewayId: String?) {
        defaults.set(enabled, forKey: Self.globalEnabledKey)
        if let gatewayId, !gatewayId.isEmpty {
            defaults.set(enabled, forKey: Self.enabledKey(for: gatewayId))
        }
    }

    func memoryCursor(defaults: UserDefaults, gatewayId: String?) -> Int64 {
        guard let gatewayId, !gatewayId.isEmpty else { return 0 }
        return Int64(defaults.integer(forKey: Self.cursorKey(for: gatewayId)))
    }

    func setMemoryCursor(_ cursor: Int64, defaults: UserDefaults, gatewayId: String) {
        defaults.set(Int(cursor), forKey: Self.cursorKey(for: gatewayId))
    }

    func clearCursor(defaults: UserDefaults, gatewayId: String) {
        defaults.removeObject(forKey: Self.cursorKey(for: gatewayId))
    }

    func scheduleDebouncedSync(gatewayStore: MacGatewayStore, persistence: IOSMemoryPersistence) {
        let gatewayId = gatewayStore.connection?.gatewayId
        guard gatewayStore.endpointRole == .cloud,
              gatewayStore.client != nil,
              isMemorySyncEnabled(defaults: gatewayStore.defaults, gatewayId: gatewayId)
        else { return }
        debounceTask?.cancel()
        let delay = debounceDuration
        debounceTask = Task { @MainActor [weak self, weak gatewayStore, weak persistence] in
            if delay > .zero {
                try? await Task.sleep(for: delay)
            }
            guard !Task.isCancelled, let self, let gatewayStore, let persistence else { return }
            self.debounceTask = nil
            await self.syncMemory(
                trigger: .localMutation,
                hintRev: nil,
                gatewayStore: gatewayStore,
                persistence: persistence
            )
        }
    }

    func syncMemory(
        trigger: IOSMemorySyncTrigger,
        hintRev: Int64?,
        gatewayStore: MacGatewayStore,
        persistence: IOSMemoryPersistence,
        nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1_000)
    ) async {
        debounceTask?.cancel()
        debounceTask = nil

        await acquireLock()
        defer { releaseLock() }

        guard gatewayStore.endpointRole == .cloud,
              let client = gatewayStore.client,
              let connection = gatewayStore.connection,
              !connection.gatewayId.isEmpty
        else { return }

        let gatewayId = connection.gatewayId
        let defaults = gatewayStore.defaults
        guard isMemorySyncEnabled(defaults: defaults, gatewayId: gatewayId) else { return }
        guard persistence.loadState == .loaded || persistence.loadState == .missing else { return }

        // Ensure local writes hook into 3s debounced sync once attached.
        if boundPersistence !== persistence {
            bindPersistence(persistence, store: gatewayStore)
        }

        _ = persistence.prepareLegacyRecordsForSync()
        _ = persistence.purgeExpiredTombstones(nowMs: nowMs)

        do {
            // Phase 1: Push dirty batches (<= 50 ops, <= 128 KiB).
            let pushedAny = try await pushAllDirty(
                client: client,
                gatewayStore: gatewayStore,
                gatewayId: gatewayId,
                deviceId: connection.deviceId,
                persistence: persistence,
                nowMs: nowMs
            )
            guard gatewayStore.client === client else { return }

            // Phase 2: Steady-state shortcut on status/dialogue hint when cursor is already caught up.
            let currentCursor = memoryCursor(defaults: defaults, gatewayId: gatewayId)
            if (trigger == .statusHint || trigger == .dialogueHint),
               !pushedAny,
               let hintRev,
               hintRev <= currentCursor
            {
                lastSyncError = nil
                return
            }

            // Phase 3: Pull changes loop until hasMore == false.
            try await pullAllChanges(
                client: client,
                gatewayStore: gatewayStore,
                gatewayId: gatewayId,
                deviceId: connection.deviceId,
                defaults: defaults,
                persistence: persistence,
                nowMs: nowMs
            )
            lastSyncError = nil
        } catch is CancellationError {
        } catch MacGatewayError.unauthorized {
            lastSyncError = MacGatewayError.unauthorized.localizedDescription
            _ = gatewayStore.forgetIfRevoked(MacGatewayError.unauthorized, for: client)
        } catch {
            // Network/transient errors preserve dirty flags for retry.
            lastSyncError = error.localizedDescription
            iosMemorySyncLogger.warning("iOS memory sync failed (\(trigger.rawValue, privacy: .public)): \(error.localizedDescription, privacy: .public)")
        }
    }

    // MARK: - Push & Pull internals

    private func pushAllDirty(
        client: MacGatewayClient,
        gatewayStore: MacGatewayStore,
        gatewayId: String,
        deviceId: String,
        persistence: IOSMemoryPersistence,
        nowMs: Int64
    ) async throws -> Bool {
        let dirty = persistence.dirtySyncRecords()
        guard !dirty.isEmpty else { return false }

        let origin = deviceId.isEmpty ? "ios" : deviceId
        let batches = Self.chunkIntoBatches(dirty, originDeviceId: origin)
        for batch in batches {
            guard gatewayStore.client === client, gatewayStore.connection?.gatewayId == gatewayId else { return true }
            let resp = try await client.pushCloudMemoryBatch(batch.request)
            guard gatewayStore.client === client else { return true }
            persistence.applySyncBatchResults(resp.results, sentByOpId: batch.sentByOpId, nowMs: nowMs)
            for item in resp.results where item.status == "rejected" {
                iosMemorySyncLogger.warning("iOS memory op rejected uid=\(item.uid, privacy: .public) reason=\(item.reason ?? "unknown", privacy: .public)")
            }
        }
        return true
    }

    private func pullAllChanges(
        client: MacGatewayClient,
        gatewayStore: MacGatewayStore,
        gatewayId: String,
        deviceId: String,
        defaults: UserDefaults,
        persistence: IOSMemoryPersistence,
        nowMs: Int64
    ) async throws {
        var cursor = memoryCursor(defaults: defaults, gatewayId: gatewayId)
        for _ in 0..<200 {
            guard gatewayStore.client === client else { return }
            let page = try await client.fetchCloudMemoryChanges(since: cursor, limit: 200)
            guard gatewayStore.client === client else { return }

            if page.resetRequired {
                try await performFullReset(
                    client: client,
                    gatewayStore: gatewayStore,
                    gatewayId: gatewayId,
                    deviceId: deviceId,
                    defaults: defaults,
                    persistence: persistence,
                    nowMs: nowMs
                )
                return
            }

            persistence.applyRemoteSyncChanges(page.items, nowMs: nowMs)
            let nextCursor = max(cursor, page.nextRev)
            setMemoryCursor(nextCursor, defaults: defaults, gatewayId: gatewayId)
            if !page.hasMore || (page.items.isEmpty && nextCursor <= cursor) {
                break
            }
            cursor = nextCursor
        }
    }

    private func performFullReset(
        client: MacGatewayClient,
        gatewayStore: MacGatewayStore,
        gatewayId: String,
        deviceId: String,
        defaults: UserDefaults,
        persistence: IOSMemoryPersistence,
        nowMs: Int64
    ) async throws {
        setMemoryCursor(0, defaults: defaults, gatewayId: gatewayId)
        var cursor: Int64 = 0
        var cloudUids: Set<String> = []
        for _ in 0..<200 {
            guard gatewayStore.client === client else { return }
            let page = try await client.fetchCloudMemoryChanges(since: cursor, limit: 200)
            guard gatewayStore.client === client else { return }
            for item in page.items {
                cloudUids.insert(item.uid)
            }
            persistence.applyRemoteSyncChanges(page.items, nowMs: nowMs)
            let nextCursor = max(cursor, page.nextRev)
            setMemoryCursor(nextCursor, defaults: defaults, gatewayId: gatewayId)
            if !page.hasMore || (page.items.isEmpty && nextCursor <= cursor) {
                break
            }
            cursor = nextCursor
        }
        persistence.markUnsyncedRecordsDirtyAfterReset(knownCloudUids: cloudUids)
        _ = try await pushAllDirty(
            client: client,
            gatewayStore: gatewayStore,
            gatewayId: gatewayId,
            deviceId: deviceId,
            persistence: persistence,
            nowMs: nowMs
        )
    }

    private struct EncodedBatch {
        let request: IOSCloudMemoryBatchRequest
        let sentByOpId: [String: IOSMemoryPersistence.PendingSyncRecord]
    }

    private static func chunkIntoBatches(
        _ pending: [IOSMemoryPersistence.PendingSyncRecord],
        originDeviceId: String
    ) -> [EncodedBatch] {
        var batches: [EncodedBatch] = []
        var currentOps: [IOSCloudMemoryBatchOp] = []
        var currentSent: [String: IOSMemoryPersistence.PendingSyncRecord] = [:]
        var currentBytes = 32
        let encoder = JSONEncoder()

        for item in pending {
            let opId = UUID().uuidString.lowercased()
            let op: IOSCloudMemoryBatchOp
            if item.isDelete {
                op = IOSCloudMemoryBatchOp(opId: opId, uid: item.uid, baseRev: item.baseRev, op: "delete", record: nil)
            } else if let record = item.record {
                let syncRecord = IOSCloudSyncMemory(
                    uid: item.uid,
                    rev: item.baseRev,
                    scope: record.scope.wireName,
                    kind: record.kind.wireName,
                    content: record.content,
                    pinned: record.pinned,
                    archived: record.archived,
                    deleted: false,
                    expiresAt: record.expiresAt?.int64Value,
                    confidence: Double(record.confidence),
                    createdAtMs: record.createdAt,
                    updatedAtMs: record.updatedAt,
                    originDeviceId: originDeviceId
                )
                op = IOSCloudMemoryBatchOp(opId: opId, uid: item.uid, baseRev: item.baseRev, op: "upsert", record: syncRecord)
            } else {
                continue
            }
            let opBytes = ((try? encoder.encode(op).count) ?? 256) + 2
            if !currentOps.isEmpty && (currentOps.count >= maxBatchOps || currentBytes + opBytes > maxBatchBytes) {
                batches.append(EncodedBatch(request: IOSCloudMemoryBatchRequest(ops: currentOps), sentByOpId: currentSent))
                currentOps = []
                currentSent = [:]
                currentBytes = 32
            }
            currentOps.append(op)
            currentSent[opId] = item
            currentBytes += opBytes
        }
        if !currentOps.isEmpty {
            batches.append(EncodedBatch(request: IOSCloudMemoryBatchRequest(ops: currentOps), sentByOpId: currentSent))
        }
        return batches
    }

    private func startNetworkMonitor() {
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let satisfied = (path.status == .satisfied)
            Task { @MainActor [weak self] in
                guard let self else { return }
                if !satisfied {
                    self.wasNetworkUnavailable = true
                } else if self.wasNetworkUnavailable {
                    self.wasNetworkUnavailable = false
                    if let store = self.observedStore {
                        let persistence = self.boundPersistence ?? .shared
                        await self.syncMemory(
                            trigger: .networkRecovery,
                            hintRev: nil,
                            gatewayStore: store,
                            persistence: persistence
                        )
                    }
                }
            }
        }
        monitor.start(queue: DispatchQueue(label: "app.amber.ios.memory-sync-net"))
        pathMonitor = monitor
    }

    private func acquireLock() async {
        if !isLocked {
            isLocked = true
            return
        }
        await withCheckedContinuation { continuation in
            lockWaiters.append(continuation)
        }
    }

    private func releaseLock() {
        if !lockWaiters.isEmpty {
            let next = lockWaiters.removeFirst()
            next.resume()
        } else {
            isLocked = false
        }
    }

    private static func enabledKey(for gatewayId: String) -> String {
        "ios.cloudMemorySync.enabled.\(gatewayId)"
    }

    private static func cursorKey(for gatewayId: String) -> String {
        "ios.cloudMemorySync.cursor.\(gatewayId)"
    }
}

// MARK: - MacGatewayStore Integration

extension MacGatewayStore {
    var isCloudMemorySyncEnabled: Bool {
        IOSCloudMemorySyncCoordinator.forStore(self).isMemorySyncEnabled(
            defaults: defaults,
            gatewayId: connection?.gatewayId
        )
    }

    func setCloudMemorySyncEnabled(_ enabled: Bool, persistence: IOSMemoryPersistence = .shared) {
        let coordinator = IOSCloudMemorySyncCoordinator.forStore(self)
        coordinator.setMemorySyncEnabled(enabled, defaults: defaults, gatewayId: connection?.gatewayId)
        if enabled, endpointRole == .cloud, client != nil {
            Task { @MainActor [weak self] in
                guard let self else { return }
                await self.syncCloudMemoryIfNeeded(
                    trigger: .toggleEnabled,
                    observedRev: nil,
                    persistence: persistence
                )
            }
        }
    }

    func cloudMemoryCursor(for gatewayId: String? = nil) -> Int64 {
        IOSCloudMemorySyncCoordinator.forStore(self).memoryCursor(
            defaults: defaults,
            gatewayId: gatewayId ?? connection?.gatewayId
        )
    }

    func bindCloudMemoryPersistence(_ persistence: IOSMemoryPersistence = .shared) {
        IOSCloudMemorySyncCoordinator.forStore(self).bindPersistence(persistence, store: self)
    }

    func syncCloudMemoryIfNeeded(
        trigger: IOSMemorySyncTrigger,
        observedRev: Int64?,
        persistence: IOSMemoryPersistence = .shared,
        nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1_000)
    ) async {
        guard endpointRole == .cloud else { return }
        await IOSCloudMemorySyncCoordinator.forStore(self).syncMemory(
            trigger: trigger,
            hintRev: observedRev,
            gatewayStore: self,
            persistence: persistence,
            nowMs: nowMs
        )
    }
}
