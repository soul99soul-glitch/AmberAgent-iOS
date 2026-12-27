import Foundation
import Network
import Observation
import os
@preconcurrency import enum GatewayCore.MemorySyncContract

private let desktopMemorySyncLogger = Logger(subsystem: "app.amber.macos", category: "DesktopMemorySync")

// MARK: - C-MEM-V1 Wire Models

struct DesktopCloudSyncMemory: Codable, Equatable, Sendable {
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
    var originDeviceName: String
    var agentId: String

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
        originDeviceId: String = "",
        originDeviceName: String = "",
        agentId: String = "global"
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
        self.originDeviceName = originDeviceName
        self.agentId = agentId
    }

    private enum CodingKeys: String, CodingKey {
        case uid, rev, scope, kind, content, pinned, archived, deleted
        case expiresAt, confidence, createdAtMs, updatedAtMs, originDeviceId, originDeviceName, agentId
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
        originDeviceName = try c.decodeIfPresent(String.self, forKey: .originDeviceName) ?? ""
        agentId = try c.decodeIfPresent(String.self, forKey: .agentId) ?? "global"
        originDeviceId = try c.decodeIfPresent(String.self, forKey: .originDeviceId) ?? ""
    }
}

struct DesktopCloudMemoryChangesResponse: Codable, Equatable, Sendable {
    var items: [DesktopCloudSyncMemory]
    var nextRev: Int64
    var hasMore: Bool
    var resetRequired: Bool

    init(items: [DesktopCloudSyncMemory], nextRev: Int64, hasMore: Bool, resetRequired: Bool = false) {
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
        items = try c.decodeIfPresent([DesktopCloudSyncMemory].self, forKey: .items) ?? []
        nextRev = try c.decodeIfPresent(Int64.self, forKey: .nextRev) ?? 0
        hasMore = try c.decodeIfPresent(Bool.self, forKey: .hasMore) ?? false
        resetRequired = try c.decodeIfPresent(Bool.self, forKey: .resetRequired) ?? false
    }
}

struct DesktopCloudMemoryBatchOp: Codable, Equatable, Sendable {
    var opId: String
    var uid: String
    var baseRev: Int64
    var op: String
    var record: DesktopCloudSyncMemory?
}

struct DesktopCloudMemoryBatchRequest: Codable, Equatable, Sendable {
    var ops: [DesktopCloudMemoryBatchOp]
}

struct DesktopCloudMemoryBatchOpResult: Codable, Equatable, Sendable {
    var opId: String
    var uid: String
    var status: String
    var rev: Int64
    var canonicalUid: String?
    var current: DesktopCloudSyncMemory?
    var reason: String?
}

struct DesktopCloudMemoryBatchResponse: Codable, Equatable, Sendable {
    var results: [DesktopCloudMemoryBatchOpResult]
    var memoryRev: Int64
}

enum DesktopMemorySyncTrigger: String, Sendable {
    case launch
    case foreground
    case networkRecovery
    case statusHint
    case localMutation
    case manualRefresh
    case toggleEnabled
}

protocol DesktopCloudMemorySync: Sendable {
    func fetchMemoryChanges(since: Int64, limit: Int) async throws -> DesktopCloudMemoryChangesResponse
    func pushMemoryBatch(_ request: DesktopCloudMemoryBatchRequest) async throws -> DesktopCloudMemoryBatchResponse
}

struct DesktopCloudClientMemorySync: DesktopCloudMemorySync {
    let client: DesktopCloudClient

    func fetchMemoryChanges(since: Int64, limit: Int) async throws -> DesktopCloudMemoryChangesResponse {
        try await client.fetchMemoryChanges(since: since, limit: limit)
    }

    func pushMemoryBatch(_ request: DesktopCloudMemoryBatchRequest) async throws -> DesktopCloudMemoryBatchResponse {
        try await client.pushMemoryBatch(request)
    }
}

/// Serial, loop-free C-MEM-V1 coordinator for macOS (`DesktopKnowledgeStore` <-> cloud `amberd`).
@MainActor @Observable
final class DesktopCloudMemoryCoordinator {
    private let knowledgeStore: DesktopKnowledgeStore
    private let defaults: UserDefaults
    @ObservationIgnored private var gatewayId: String?
    @ObservationIgnored private var deviceId: String = "mac"
    @ObservationIgnored private var sync: (any DesktopCloudMemorySync)?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var isLocked = false
    @ObservationIgnored private var lockWaiters: [CheckedContinuation<Void, Never>] = []
    @ObservationIgnored private var debounceTask: Task<Void, Never>?
    @ObservationIgnored private var pathMonitor: NWPathMonitor?
    @ObservationIgnored private var wasNetworkUnavailable = false

    @ObservationIgnored var debounceDuration: Duration = .seconds(3)
    @ObservationIgnored var onUnauthorized: (() -> Void)?
    private(set) var lastSyncError: String?
    private(set) var isSyncing = false

    init(
        knowledgeStore: DesktopKnowledgeStore,
        defaults: UserDefaults = .standard,
        enableNetworkMonitor: Bool = false
    ) {
        self.knowledgeStore = knowledgeStore
        self.defaults = defaults
        self.isMemorySyncEnabled = defaults.object(forKey: Self.globalEnabledKey) as? Bool ?? true
        knowledgeStore.memorySyncCoordinator = self
        knowledgeStore.onLocalMemoryMutation = { [weak self] in
            self?.scheduleDebouncedSync()
        }
        if enableNetworkMonitor {
            startNetworkMonitor()
        }
    }

    deinit {
        pathMonitor?.cancel()
    }

    /// Memory cloud sync switch (default ON per spec §6).
    private(set) var isMemorySyncEnabled: Bool

    private(set) var fullSyncEnabled = false
    var syncEnabled: Bool { fullSyncEnabled || isMemorySyncEnabled }

    func canUpload(_ record: DesktopMemoryRecord) -> Bool {
        syncEnabled && sync != nil && gatewayId != nil && (fullSyncEnabled || record.agentId == "global")
    }

    private func scoped(_ key: String) -> String { "\(key).\(gatewayId ?? "").\(deviceId)" }

    func setFullSyncEnabled(_ enabled: Bool) {
        guard gatewayId != nil, enabled != fullSyncEnabled else { return }
        generation += 1
        debounceTask?.cancel()
        fullSyncEnabled = enabled
        defaults.set(enabled, forKey: scoped("cloudFullMemorySyncEnabled"))
        if enabled {
            let epoch = generation
            Task { [weak self] in
                guard let self, generation == epoch else { return }
                await syncMemory(trigger: .toggleEnabled, remoteRevHint: nil)
            }
        }
    }

    private func storedSyncEnabled() -> Bool {
        guard let gatewayId, !gatewayId.isEmpty else {
            return defaults.object(forKey: Self.globalEnabledKey) as? Bool ?? true
        }
        let key = Self.enabledKey(for: gatewayId)
        if let explicit = defaults.object(forKey: key) as? Bool {
            return explicit
        }
        return defaults.object(forKey: Self.globalEnabledKey) as? Bool ?? true
    }

    func setMemorySyncEnabled(_ enabled: Bool) {
        isMemorySyncEnabled = enabled
        defaults.set(enabled, forKey: Self.globalEnabledKey)
        if let gatewayId, !gatewayId.isEmpty {
            defaults.set(enabled, forKey: Self.enabledKey(for: gatewayId))
        }
        // A change to the incremental preference does not change an active full sync.
        guard !fullSyncEnabled else { return }
        generation += 1
        if enabled {
            let epoch = generation
            Task { @MainActor [weak self] in
                guard let self, epoch == generation else { return }
                await self.syncMemory(trigger: .toggleEnabled, remoteRevHint: nil)
            }
        }
    }

    var memoryCursor: Int64 {
        guard let gatewayId, !gatewayId.isEmpty else { return 0 }
        return Int64(defaults.integer(forKey: fullSyncEnabled ? scoped("cloudFullMemoryCursor") : Self.cursorKey(for: gatewayId)))
    }

    func attach(gatewayId: String, deviceId: String, sync: (any DesktopCloudMemorySync)?) {
        generation += 1
        debounceTask?.cancel()
        debounceTask = nil
        self.gatewayId = gatewayId
        self.isMemorySyncEnabled = storedSyncEnabled()
        self.deviceId = deviceId.isEmpty ? "mac" : deviceId
        knowledgeStore.localSyncDeviceId = self.deviceId
        fullSyncEnabled = defaults.bool(forKey: scoped("cloudFullMemorySyncEnabled"))
        self.sync = sync
        lastSyncError = nil
    }

    func detach(clearCursorForGateway gatewayId: String? = nil) {
        debounceTask?.cancel()
        debounceTask = nil
        generation += 1
        let target = gatewayId ?? self.gatewayId
        if let target, !target.isEmpty {
            defaults.removeObject(forKey: Self.cursorKey(for: target))
        }
        fullSyncEnabled = false
        knowledgeStore.localSyncDeviceId = nil
        self.gatewayId = nil
        self.isMemorySyncEnabled = storedSyncEnabled()
        self.sync = nil
        lastSyncError = nil
    }

    func syncMemory(
        trigger: DesktopMemorySyncTrigger,
        remoteRevHint: Int64?,
        nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1_000)
    ) async {
        debounceTask?.cancel()
        debounceTask = nil

        let generation = self.generation
        await acquireLock()
        defer { releaseLock() }

        guard generation == self.generation, syncEnabled, !Task.isCancelled, let sync, let gatewayId, !gatewayId.isEmpty else { return }
        isSyncing = true
        defer { isSyncing = false }

        do {
            _ = try knowledgeStore.prepareLegacyRecordsForSync()
            _ = try knowledgeStore.purgeExpiredTombstones(nowMs: nowMs)

            if fullSyncEnabled && !defaults.bool(forKey: scoped("cloudFullMemoryReconciled")) {
                try await pullAllChanges(using: sync, gatewayId: gatewayId, generation: generation, nowMs: nowMs, reconcile: true)
                try checkActive(generation)
                defaults.set(true, forKey: scoped("cloudFullMemoryReconciled"))
                lastSyncError = nil
                return
            }

            // Phase 1: Push dirty batches (<= 50 ops & <= 128 KiB each).
            let pushedAny = try await pushAllDirty(using: sync, generation: generation, nowMs: nowMs)
            try checkActive(generation)

            // Phase 2: Steady-state shortcut on status hint when cursor is up-to-date and nothing was pushed.
            if trigger == .statusHint, !pushedAny, let hint = remoteRevHint, hint == memoryCursor {
                lastSyncError = nil
                return
            }

            // Phase 3: Pull changes loop until hasMore == false.
            try await pullAllChanges(using: sync, gatewayId: gatewayId, generation: generation, nowMs: nowMs)
            lastSyncError = nil
        } catch is CancellationError {
        } catch DesktopCloudError.unauthorized {
            guard self.generation == generation else { return }
            lastSyncError = DesktopCloudError.unauthorized.localizedDescription
            onUnauthorized?()
        } catch {
            guard self.generation == generation else { return }
            // Network/transient failure keeps dirty flags intact for next sync.
            lastSyncError = error.localizedDescription
            desktopMemorySyncLogger.warning("Memory sync failed (\(trigger.rawValue, privacy: .public)): \(error.localizedDescription, privacy: .public)")
        }
    }

    // MARK: - Push & Pull internals

    private func checkActive(_ generation: Int) throws {
        guard generation == self.generation, syncEnabled, !Task.isCancelled else {
            throw CancellationError()
        }
    }

    private func pushAllDirty(
        using sync: any DesktopCloudMemorySync,
        generation: Int,
        nowMs: Int64
    ) async throws -> Bool {
        var sentUpserts = Set<String>()
        var sentDeletes = Set<String>()
        while true {
            try checkActive(generation)
            // MainActor edits can revoke consent or change a row during the preceding request.
            let pending = knowledgeStore.dirtyRecordsForSync().filter { row in
                guard fullSyncEnabled || row.agentId == "global" else { return false }
                return row.deleted ? !sentDeletes.contains(row.uid) : !sentUpserts.contains(row.uid)
            }
            let oversized = pending.filter { !$0.deleted && $0.content.utf16.count > MemorySyncContract.maxContentLength }
            for record in oversized {
                let result = DesktopCloudMemoryBatchOpResult(opId: record.uid, uid: record.uid, status: "rejected", rev: 0, reason: "content_too_long")
                try knowledgeStore.applySyncBatchResults([result], sentByOpId: [record.uid: record], nowMs: nowMs)
                sentUpserts.insert(record.uid)
            }
            let deviceName = fullSyncEnabled ? DesktopSyncText.device(DesktopCloudSelfStore.deviceName) : ""
            guard let batch = try Self.nextBatch(pending.filter { $0.deleted || !sentUpserts.contains($0.uid) },
                originDeviceId: deviceId, originDeviceName: deviceName) else { break }
            let upserts = batch.request.ops.filter { $0.op == "upsert" }
            try knowledgeStore.markUploadAttempted(for: Set(upserts.map(\.uid)))
            let resp = try await sync.pushMemoryBatch(batch.request)
            try checkActive(generation)
            try knowledgeStore.applySyncBatchResults(resp.results, sentByOpId: batch.sentByOpId, nowMs: nowMs)
            sentUpserts.formUnion(upserts.map(\.uid))
            sentDeletes.formUnion(batch.request.ops.filter { $0.op == "delete" }.map(\.uid))
            for item in resp.results where item.status == "rejected" {
                desktopMemorySyncLogger.warning("Memory op rejected uid=\(item.uid, privacy: .public) reason=\(item.reason ?? "unknown", privacy: .public)")
            }
        }
        return !sentUpserts.isEmpty || !sentDeletes.isEmpty
    }

    private func pullAllChanges(
        using sync: any DesktopCloudMemorySync,
        gatewayId: String,
        generation: Int,
        nowMs: Int64, reconcile: Bool = false
    ) async throws {
        var cursor = reconcile ? 0 : memoryCursor
        var resetting = reconcile
        var cloudUids = Set<String>()
        while true {
            try checkActive(generation)
            let page = try await sync.fetchMemoryChanges(since: cursor, limit: MemorySyncContract.maxChangesLimit)
            try checkActive(generation)
            if page.resetRequired || page.nextRev < cursor {
                guard cursor > 0, !resetting else { throw DesktopCloudError.invalidResponse }
                cursor = 0
                cloudUids.removeAll()
                resetting = true
                continue
            }
            guard !page.hasMore || page.nextRev > cursor else { throw DesktopCloudError.invalidResponse }
            try knowledgeStore.applyRemoteSyncChanges(page.items.filter { fullSyncEnabled || $0.agentId == "global" }, nowMs: nowMs)
            if resetting { cloudUids.formUnion(page.items.map(\.uid)) }
            cursor = max(cursor, page.nextRev)
            if !resetting { setMemoryCursor(cursor, for: gatewayId) }
            if !page.hasMore { break }
        }
        if resetting {
            // Keep the expired cursor until reconciliation is durable, including across process exits.
            try knowledgeStore.markUnsyncedRecordsDirtyAfterReset(knownCloudUids: cloudUids, includeBots: fullSyncEnabled)
            setMemoryCursor(cursor, for: gatewayId)
            _ = try await pushAllDirty(using: sync, generation: generation, nowMs: nowMs)
        }
    }

    private struct EncodedBatch {
        let request: DesktopCloudMemoryBatchRequest
        let sentByOpId: [String: DesktopMemoryRecord]
    }

    private static func nextBatch(
        _ records: [DesktopMemoryRecord],
        originDeviceId: String, originDeviceName: String
    ) throws -> EncodedBatch? {
        var currentOps: [DesktopCloudMemoryBatchOp] = []
        var currentSent: [String: DesktopMemoryRecord] = [:]
        var currentBytes = 32 // wrapper overhead {"ops":[]}
        let encoder = JSONEncoder()

        for record in records {
            let opId = UUID().uuidString.lowercased()
            let op: DesktopCloudMemoryBatchOp
            if record.deleted {
                op = DesktopCloudMemoryBatchOp(opId: opId, uid: record.uid, baseRev: record.syncedRev, op: "delete", record: nil)
            } else {
                let syncRecord = DesktopCloudSyncMemory(
                    uid: record.uid,
                    rev: record.syncedRev,
                    scope: record.scope.rawValue,
                    kind: record.kind.rawValue,
                    content: record.content,
                    pinned: record.pinned,
                    archived: record.archived,
                    deleted: false,
                    expiresAt: record.expiresAt,
                    confidence: record.confidence,
                    createdAtMs: record.createdAt,
                    updatedAtMs: record.updatedAt,
                    originDeviceId: originDeviceId, originDeviceName: originDeviceName, agentId: record.agentId
                )
                op = DesktopCloudMemoryBatchOp(opId: opId, uid: record.uid, baseRev: record.syncedRev, op: "upsert", record: syncRecord)
            }
            let opBytes = try encoder.encode(op).count + 2
            if !currentOps.isEmpty && (currentOps.count >= MemorySyncContract.maxBatchOps || currentBytes + opBytes > MemorySyncContract.maxBatchBytes) {
                break
            }
            currentOps.append(op)
            currentSent[opId] = record
            currentBytes += opBytes
        }
        guard !currentOps.isEmpty else { return nil }
        return EncodedBatch(request: DesktopCloudMemoryBatchRequest(ops: currentOps), sentByOpId: currentSent)
    }

    // MARK: - Debounce, Lock, Network Monitor & UserDefaults

    private func scheduleDebouncedSync() {
        guard syncEnabled, sync != nil else { return }
        debounceTask?.cancel()
        let delay = debounceDuration
        debounceTask = Task { @MainActor [weak self] in
            if delay > .zero {
                try? await Task.sleep(for: delay)
            }
            guard !Task.isCancelled, let self else { return }
            self.debounceTask = nil
            await self.syncMemory(trigger: .localMutation, remoteRevHint: nil)
        }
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
                    await self.syncMemory(trigger: .networkRecovery, remoteRevHint: nil)
                }
            }
        }
        monitor.start(queue: DispatchQueue(label: "app.amber.macos.memory-sync-net"))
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

    private static let globalEnabledKey = "desktop.cloudSelf.memorySyncEnabled"

    private static func enabledKey(for gatewayId: String) -> String {
        "desktop.cloudSelf.memorySyncEnabled.\(gatewayId)"
    }

    private static func cursorKey(for gatewayId: String) -> String {
        "desktop.cloudSelf.memoryCursor.\(gatewayId)"
    }

    private func setMemoryCursor(_ cursor: Int64, for gatewayId: String) {
        defaults.set(Int(cursor), forKey: fullSyncEnabled ? scoped("cloudFullMemoryCursor") : Self.cursorKey(for: gatewayId))
    }
}
