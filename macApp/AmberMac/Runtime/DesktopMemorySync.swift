import Foundation
import Network
import os
@preconcurrency import GatewayCore

private let desktopMemorySyncLogger = Logger(subsystem: "app.amber.macos", category: "DesktopMemorySync")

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
    func fetchMemoryChanges(since: Int64, limit: Int) async throws -> MemoryChangesResponse
    func pushMemoryBatch(_ request: MemoryBatchRequest) async throws -> MemoryBatchResponse
}

struct DesktopCloudClientMemorySync: DesktopCloudMemorySync {
    let client: DesktopCloudClient

    func fetchMemoryChanges(since: Int64, limit: Int) async throws -> MemoryChangesResponse {
        try await client.fetchMemoryChanges(since: since, limit: limit)
    }

    func pushMemoryBatch(_ request: MemoryBatchRequest) async throws -> MemoryBatchResponse {
        try await client.pushMemoryBatch(request)
    }
}

/// Serial, loop-free C-MEM-V1 coordinator for macOS (`DesktopKnowledgeStore` <-> cloud `amberd`).
@MainActor
final class DesktopCloudMemoryCoordinator {
    private let knowledgeStore: DesktopKnowledgeStore
    private let defaults: UserDefaults
    private var gatewayId: String?
    private var deviceId: String = "mac"
    private var sync: (any DesktopCloudMemorySync)?
    private var isLocked = false
    private var lockWaiters: [CheckedContinuation<Void, Never>] = []
    private var debounceTask: Task<Void, Never>?
    private var pathMonitor: NWPathMonitor?
    private var wasNetworkUnavailable = false

    var debounceDuration: Duration = .seconds(3)
    var onUnauthorized: (() -> Void)?
    private(set) var lastSyncError: String?
    private(set) var isSyncing = false

    init(
        knowledgeStore: DesktopKnowledgeStore,
        defaults: UserDefaults = .standard,
        enableNetworkMonitor: Bool = false
    ) {
        self.knowledgeStore = knowledgeStore
        self.defaults = defaults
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
    var isMemorySyncEnabled: Bool {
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
        defaults.set(enabled, forKey: Self.globalEnabledKey)
        if let gatewayId, !gatewayId.isEmpty {
            defaults.set(enabled, forKey: Self.enabledKey(for: gatewayId))
        }
        if enabled {
            Task { @MainActor [weak self] in
                await self?.syncMemory(trigger: .toggleEnabled, remoteRevHint: nil)
            }
        }
    }

    var memoryCursor: Int64 {
        guard let gatewayId, !gatewayId.isEmpty else { return 0 }
        return Int64(defaults.integer(forKey: Self.cursorKey(for: gatewayId)))
    }

    func attach(gatewayId: String, deviceId: String, sync: (any DesktopCloudMemorySync)?) {
        debounceTask?.cancel()
        debounceTask = nil
        self.gatewayId = gatewayId
        self.deviceId = deviceId.isEmpty ? "mac" : deviceId
        self.sync = sync
        lastSyncError = nil
    }

    func detach(clearCursorForGateway gatewayId: String? = nil) {
        debounceTask?.cancel()
        debounceTask = nil
        let target = gatewayId ?? self.gatewayId
        if let target, !target.isEmpty {
            defaults.removeObject(forKey: Self.cursorKey(for: target))
        }
        self.gatewayId = nil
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

        await acquireLock()
        defer { releaseLock() }

        guard isMemorySyncEnabled, let sync, let gatewayId, !gatewayId.isEmpty else { return }

        isSyncing = true
        defer { isSyncing = false }

        do {
            _ = try knowledgeStore.prepareLegacyRecordsForSync()
            _ = try knowledgeStore.purgeExpiredTombstones(nowMs: nowMs)

            // Phase 1: Push dirty batches (<= 50 ops & <= 128 KiB each).
            let pushedAny = try await pushAllDirty(using: sync, gatewayId: gatewayId, nowMs: nowMs)
            guard self.gatewayId == gatewayId else { return }

            // Phase 2: Steady-state shortcut on status hint when cursor is up-to-date and nothing was pushed.
            if trigger == .statusHint, !pushedAny, let hint = remoteRevHint, hint <= memoryCursor {
                lastSyncError = nil
                return
            }

            // Phase 3: Pull changes loop until hasMore == false.
            try await pullAllChanges(using: sync, gatewayId: gatewayId, nowMs: nowMs)
            lastSyncError = nil
        } catch is CancellationError {
        } catch DesktopCloudError.unauthorized {
            lastSyncError = DesktopCloudError.unauthorized.localizedDescription
            onUnauthorized?()
        } catch {
            // Network/transient failure keeps dirty flags intact for next sync.
            lastSyncError = error.localizedDescription
            desktopMemorySyncLogger.warning("Memory sync failed (\(trigger.rawValue, privacy: .public)): \(error.localizedDescription, privacy: .public)")
        }
    }

    // MARK: - Push & Pull internals

    private func pushAllDirty(
        using sync: any DesktopCloudMemorySync,
        gatewayId: String,
        nowMs: Int64
    ) async throws -> Bool {
        let dirty = knowledgeStore.dirtyRecordsForSync()
        guard !dirty.isEmpty else { return false }

        let batches = Self.chunkIntoBatches(dirty, originDeviceId: deviceId)
        for batch in batches {
            guard self.gatewayId == gatewayId else { return true }
            let resp = try await sync.pushMemoryBatch(batch.request)
            guard self.gatewayId == gatewayId else { return true }
            try knowledgeStore.applySyncBatchResults(resp.results, sentByOpId: batch.sentByOpId, nowMs: nowMs)
            for item in resp.results where item.status == "rejected" {
                desktopMemorySyncLogger.warning("Memory op rejected uid=\(item.uid, privacy: .public) reason=\(item.reason ?? "unknown", privacy: .public)")
            }
        }
        return true
    }

    private func pullAllChanges(
        using sync: any DesktopCloudMemorySync,
        gatewayId: String,
        nowMs: Int64
    ) async throws {
        var cursor = memoryCursor
        for _ in 0..<200 {
            guard self.gatewayId == gatewayId else { return }
            let page = try await sync.fetchMemoryChanges(since: cursor, limit: MemorySyncContract.maxChangesLimit)
            guard self.gatewayId == gatewayId else { return }

            if page.resetRequired {
                try await performFullReset(using: sync, gatewayId: gatewayId, nowMs: nowMs)
                return
            }

            try knowledgeStore.applyRemoteSyncChanges(page.items, nowMs: nowMs)
            let nextCursor = max(cursor, page.nextRev)
            setMemoryCursor(nextCursor, for: gatewayId)
            if !page.hasMore || (page.items.isEmpty && nextCursor <= cursor) {
                break
            }
            cursor = nextCursor
        }
    }

    private func performFullReset(
        using sync: any DesktopCloudMemorySync,
        gatewayId: String,
        nowMs: Int64
    ) async throws {
        setMemoryCursor(0, for: gatewayId)
        var cursor: Int64 = 0
        var cloudUids: Set<String> = []
        for _ in 0..<200 {
            guard self.gatewayId == gatewayId else { return }
            let page = try await sync.fetchMemoryChanges(since: cursor, limit: MemorySyncContract.maxChangesLimit)
            guard self.gatewayId == gatewayId else { return }
            for item in page.items {
                cloudUids.insert(item.uid)
            }
            try knowledgeStore.applyRemoteSyncChanges(page.items, nowMs: nowMs)
            let nextCursor = max(cursor, page.nextRev)
            setMemoryCursor(nextCursor, for: gatewayId)
            if !page.hasMore || (page.items.isEmpty && nextCursor <= cursor) {
                break
            }
            cursor = nextCursor
        }
        try knowledgeStore.markUnsyncedRecordsDirtyAfterReset(knownCloudUids: cloudUids)
        _ = try await pushAllDirty(using: sync, gatewayId: gatewayId, nowMs: nowMs)
    }

    private struct EncodedBatch {
        let request: MemoryBatchRequest
        let sentByOpId: [String: DesktopMemoryRecord]
    }

    private static func chunkIntoBatches(
        _ records: [DesktopMemoryRecord],
        originDeviceId: String
    ) -> [EncodedBatch] {
        var batches: [EncodedBatch] = []
        var currentOps: [MemoryBatchOp] = []
        var currentSent: [String: DesktopMemoryRecord] = [:]
        var currentBytes = 32 // wrapper overhead {"ops":[]}
        let encoder = JSONEncoder()

        for record in records {
            let opId = UUID().uuidString.lowercased()
            let op: MemoryBatchOp
            if record.deleted {
                op = MemoryBatchOp(opId: opId, uid: record.uid, baseRev: record.syncedRev, op: "delete", record: nil)
            } else {
                let syncRecord = SyncMemoryRecord(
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
                    originDeviceId: originDeviceId
                )
                op = MemoryBatchOp(opId: opId, uid: record.uid, baseRev: record.syncedRev, op: "upsert", record: syncRecord)
            }
            let opBytes = ((try? encoder.encode(op).count) ?? 256) + 2
            if !currentOps.isEmpty && (currentOps.count >= MemorySyncContract.maxBatchOps || currentBytes + opBytes > MemorySyncContract.maxBatchBytes) {
                batches.append(EncodedBatch(request: MemoryBatchRequest(ops: currentOps), sentByOpId: currentSent))
                currentOps = []
                currentSent = [:]
                currentBytes = 32
            }
            currentOps.append(op)
            currentSent[opId] = record
            currentBytes += opBytes
        }
        if !currentOps.isEmpty {
            batches.append(EncodedBatch(request: MemoryBatchRequest(ops: currentOps), sentByOpId: currentSent))
        }
        return batches
    }

    // MARK: - Debounce, Lock, Network Monitor & UserDefaults

    private func scheduleDebouncedSync() {
        guard isMemorySyncEnabled, sync != nil else { return }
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
        defaults.set(Int(cursor), forKey: Self.cursorKey(for: gatewayId))
    }
}
