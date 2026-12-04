import Foundation
import os
@preconcurrency import GatewayCore

private let desktopSoulSyncLogger = Logger(subsystem: "app.amber.macos", category: "DesktopSoulSync")

enum DesktopCloudSoulPutOutcome: Equatable, Sendable {
    case accepted(AmberControl.SoulState)
    case conflict(current: AmberControl.SoulState)
    case badRequest(String)
}

enum DesktopSoulReconcileTrigger: String, Sendable {
    case launch
    case foreground
    case networkRecovery
    case statusHint
    case localMutation
    case manualRefresh
}

private struct DesktopCloudSoulConflictResponse: Decodable {
    let error: String?
    let current: AmberControl.SoulState
}

/// Transport contract for `/v2/soul` (`C-SOUL-V1.1`).
/// `DesktopCloudClientSoulSync` in production; memory fake in unit tests.
protocol DesktopCloudSoulSync: Sendable {
    func fetchSoul() async throws -> AmberControl.SoulState
    func putSoul(_ request: AmberControl.SoulPutRequest) async throws -> DesktopCloudSoulPutOutcome
}

struct DesktopCloudClientSoulSync: DesktopCloudSoulSync {
    let client: DesktopCloudClient

    func fetchSoul() async throws -> AmberControl.SoulState {
        let (status, data) = try await client.sendRaw("GET", "/v2/soul")
        if status == 403 { throw DesktopCloudError.unauthorized }
        if let error = DesktopCloudClient.responseError(status: status, data: data) { throw error }
        return try await client.decode(data)
    }

    func putSoul(_ request: AmberControl.SoulPutRequest) async throws -> DesktopCloudSoulPutOutcome {
        let encoded = try JSONEncoder().encode(request)
        let (status, data) = try await client.sendRaw("PUT", "/v2/soul", rawBody: encoded)
        switch status {
        case 200..<300:
            let state: AmberControl.SoulState = try await client.decode(data)
            return .accepted(state)
        case 409:
            if let conflict = try? JSONDecoder().decode(DesktopCloudSoulConflictResponse.self, from: data) {
                return .conflict(current: conflict.current)
            }
            let message = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] as? String
            throw DesktopCloudError.conflict(message ?? "soul_revision_conflict")
        case 400:
            let message = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] as? String
            return .badRequest(message ?? "invalid_soul_payload")
        case 401, 403:
            throw DesktopCloudError.unauthorized
        default:
            if let mapped = DesktopCloudClient.responseError(status: status, data: data) {
                throw mapped
            }
            throw DesktopCloudError.server("云端服务暂时不可用，请稍后重试")
        }
    }
}

/// Loop-free, clock-independent C-SOUL-V1.1 two-way synchronizer between macOS `DesktopAgentSoulStore`
/// and cloud `amberd` `/v2/soul`.
///
/// Key invariants:
/// 1. Uses `baseRevision = syncedRevision` (server-authoritative revision stored per `gatewayId`) + 409
///    conflict backup instead of wall-clock (`updatedAtMs`) comparison.
/// 2. `applyRemote(_:)` never truncates remote content, never sets `pendingPush`, and never emits `onLocalMutation`.
/// 3. Strict serial mutex via FIFO waiters + 1s debounce on local edits.
/// 4. Preserves and passes through `userAddressing` and `avatarPresetId` without loss.
@MainActor
final class DesktopCloudSoulCoordinator {
    private let soulStore: DesktopAgentSoulStore
    private let defaults: UserDefaults
    private var bindingGeneration = 0
    private var gatewayId: String?
    private var sync: (any DesktopCloudSoulSync)?
    private var isLocked = false
    private var lockWaiters: [CheckedContinuation<Void, Never>] = []
    private var debounceTask: Task<Void, Never>?
    var debounceDuration: Duration = .seconds(1)
    var onUnauthorized: (() -> Void)?
    private(set) var lastSyncError: String?

    init(soulStore: DesktopAgentSoulStore, defaults: UserDefaults = .standard) {
        self.soulStore = soulStore
        self.defaults = defaults
        soulStore.onLocalMutation = { [weak self] _ in
            guard let self else { return }
            self.defaults.removeObject(forKey: Self.rejectedSeedGatewayKey)
            self.markPendingLocalPush(true)
            if let gatewayId = self.gatewayId, !gatewayId.isEmpty, !self.hasForeignOrigin(for: gatewayId) {
                self.setOriginGatewayId(gatewayId)
            }
            self.scheduleDebouncedReconcile()
        }
    }

    var syncedGatewayId: String? {
        gatewayId ?? defaults.string(forKey: Self.syncedGatewayDefaultsKey)
    }

    var originGatewayId: String? {
        defaults.string(forKey: Self.originGatewayDefaultsKey)
    }

    var syncedRevision: Int64 {
        guard let gatewayId, !gatewayId.isEmpty else { return 0 }
        return Int64(defaults.integer(forKey: Self.syncedRevisionDefaultsKey(for: gatewayId)))
    }

    var hasPendingLocalPush: Bool {
        guard let key = pendingKey else { return false }
        return defaults.bool(forKey: key)
    }

    func attach(gatewayId: String, sync: (any DesktopCloudSoulSync)?) {
        debounceTask?.cancel()
        debounceTask = nil
        if let previous = syncedGatewayId, !previous.isEmpty, previous != gatewayId,
           originGatewayId == nil, !soulStore.isDefault {
            setOriginGatewayId(previous)
        }
        if syncedGatewayId != gatewayId {
            defaults.removeObject(forKey: Self.rejectedSeedGatewayKey)
            defaults.removeObject(forKey: Self.pendingDefaultsKey(for: gatewayId))
            defaults.removeObject(forKey: Self.syncedRevisionDefaultsKey(for: gatewayId))
        }
        bindingGeneration += 1
        self.gatewayId = gatewayId
        self.sync = sync
        if !gatewayId.isEmpty {
            defaults.set(gatewayId, forKey: Self.syncedGatewayDefaultsKey)
        }
        lastSyncError = nil
        if hasForeignOrigin(for: gatewayId) {
            do {
                if !soulStore.isDefault {
                    try soulStore.saveConflictBackup(soulStore.makeDraft(reason: "切换网关前已保留原人设"))
                }
                try soulStore.applyRemote(AmberControl.SoulState())
                setOriginGatewayId(nil)
            } catch {
                lastSyncError = error.localizedDescription
            }
        }
    }

    func detach(clearPendingForGateway gatewayId: String? = nil) {
        debounceTask?.cancel()
        debounceTask = nil
        let targetId = gatewayId ?? self.gatewayId
        if let id = targetId, !id.isEmpty {
            if originGatewayId == nil, !soulStore.isDefault {
                setOriginGatewayId(id)
            }
            defaults.removeObject(forKey: Self.pendingDefaultsKey(for: id))
            defaults.removeObject(forKey: Self.syncedRevisionDefaultsKey(for: id))
        }
        defaults.removeObject(forKey: Self.syncedGatewayDefaultsKey)
        bindingGeneration += 1
        self.gatewayId = nil
        self.sync = nil
        lastSyncError = nil
    }

    func reconcile(remoteRevisionHint: Int64?) async {
        let trigger: DesktopSoulReconcileTrigger = (remoteRevisionHint == nil) ? .manualRefresh : .statusHint
        await reconcile(trigger: trigger, remoteRevisionHint: remoteRevisionHint)
    }

    func reconcile(trigger: DesktopSoulReconcileTrigger, remoteRevisionHint: Int64?) async {
        debounceTask?.cancel()
        debounceTask = nil

        let generation = bindingGeneration
        await acquireLock()
        defer { releaseLock() }

        guard generation == bindingGeneration, let sync, let gatewayId, !gatewayId.isEmpty else { return }

        // Step 1: Pending local mutation -> PUT(local, baseRevision = syncedRevision)
        if hasPendingLocalPush, !hasForeignOrigin(for: gatewayId) {
            await flushPendingPush(using: sync, gatewayId: gatewayId)
            return
        }

        // Step 2: Steady-state shortcut (0 HTTP calls when hint matches syncedRevision)
        if !hasForeignOrigin(for: gatewayId), let hint = remoteRevisionHint, hint == syncedRevision {
            let needsSeed = hint == 0 && canSeed(gatewayId)
            if !needsSeed {
                lastSyncError = nil
                return
            }
        }

        // Step 3: GET /v2/soul + first-attach rules
        do {
            let remote = try await sync.fetchSoul()
            guard generation == bindingGeneration else { return }
            if hasPendingLocalPush, !hasForeignOrigin(for: gatewayId) {
                await flushPendingPush(using: sync, gatewayId: gatewayId)
                return
            }

            // First-attach rule #2: local persona came from another gateway -> backup & adopt cloud/default, never push.
            if hasForeignOrigin(for: gatewayId), !soulStore.isDefault {
                try soulStore.saveConflictBackup(soulStore.makeDraft(reason: "切换网关前已保留原人设"))
                if remote.revision == 0 {
                    try soulStore.applyRemote(AmberControl.SoulState())
                    setSyncedRevision(0, for: gatewayId)
                    setOriginGatewayId(nil)
                } else {
                    try soulStore.applyRemote(remote)
                    setSyncedRevision(remote.revision, for: gatewayId)
                    setOriginGatewayId(remote.isDefault ? nil : gatewayId)
                }
                markPendingLocalPush(false)
                lastSyncError = nil
                return
            }

            // First-attach rule #1: cloud rev == 0 and local has custom persona with empty/matching origin -> seed PUT(baseRevision=0)
            if remote.revision == 0 {
                if canSeed(gatewayId) {
                    markPendingLocalPush(true)
                    _ = await pushLocalState(using: sync, gatewayId: gatewayId, baseRevision: 0)
                } else {
                    setSyncedRevision(0, for: gatewayId)
                    lastSyncError = nil
                }
                return
            }

            // First-attach rule #3: cloud rev > 0, never synced with this gateway (syncedRevision == 0), local custom differs -> backup & adopt cloud
            if syncedRevision == 0, !soulStore.isDefault, !soulStore.contentMatches(remote) {
                try soulStore.saveConflictBackup(soulStore.makeDraft(reason: "首次连接云端，已采用云端人设并保留本机版本"))
                try soulStore.applyRemote(remote)
                setSyncedRevision(remote.revision, for: gatewayId)
                setOriginGatewayId(remote.isDefault ? nil : gatewayId)
                markPendingLocalPush(false)
                lastSyncError = nil
                return
            }

            if remote.revision != syncedRevision {
                try soulStore.applyRemote(remote)
                setSyncedRevision(remote.revision, for: gatewayId)
                setOriginGatewayId(remote.isDefault ? nil : gatewayId)
            }
            lastSyncError = nil
        } catch is CancellationError {
        } catch DesktopCloudError.unauthorized {
            guard generation == bindingGeneration else { return }
            lastSyncError = DesktopCloudError.unauthorized.localizedDescription
            onUnauthorized?()
        } catch {
            guard generation == bindingGeneration else { return }
            lastSyncError = error.localizedDescription
        }
    }

    func syncNow() async {
        await reconcile(trigger: .manualRefresh, remoteRevisionHint: nil)
    }

    // MARK: - Private

    private static let rejectedSeedGatewayKey = "desktop.cloudSelf.soulRejectedSeedGateway"
    private static let syncedGatewayDefaultsKey = "desktop.cloudSelf.soulSyncedGatewayId"
    private static let originGatewayDefaultsKey = "desktop.cloudSelf.soulOriginGatewayId"

    private var pendingKey: String? {
        gatewayId.map(Self.pendingDefaultsKey(for:))
    }

    private static func pendingDefaultsKey(for gatewayId: String) -> String {
        "desktop.cloudSelf.soulPendingPush.\(gatewayId)"
    }

    private static func syncedRevisionDefaultsKey(for gatewayId: String) -> String {
        "desktop.cloudSelf.soulSyncedRevision.\(gatewayId)"
    }

    private func setSyncedRevision(_ revision: Int64, for gatewayId: String) {
        defaults.set(Int(revision), forKey: Self.syncedRevisionDefaultsKey(for: gatewayId))
    }

    private func setOriginGatewayId(_ id: String?) {
        if let id, !id.isEmpty {
            defaults.set(id, forKey: Self.originGatewayDefaultsKey)
        } else {
            defaults.removeObject(forKey: Self.originGatewayDefaultsKey)
        }
    }

    private func hasForeignOrigin(for gatewayId: String) -> Bool {
        guard let origin = originGatewayId, !origin.isEmpty else { return false }
        return origin != gatewayId
    }

    private func canSeed(_ gatewayId: String) -> Bool {
        !soulStore.isDefault && !hasForeignOrigin(for: gatewayId) && defaults.string(forKey: Self.rejectedSeedGatewayKey) != gatewayId
    }

    private func markPendingLocalPush(_ pending: Bool) {
        guard let key = pendingKey else { return }
        if pending {
            defaults.set(true, forKey: key)
        } else {
            defaults.removeObject(forKey: key)
        }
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

    private func scheduleDebouncedReconcile() {
        guard sync != nil else { return }
        debounceTask?.cancel()
        let delay = debounceDuration
        debounceTask = Task { @MainActor [weak self] in
            if delay > .zero {
                try? await Task.sleep(for: delay)
            }
            guard !Task.isCancelled, let self else { return }
            self.debounceTask = nil
            await self.reconcile(trigger: .localMutation, remoteRevisionHint: nil)
        }
    }

    private func flushPendingPush(using sync: any DesktopCloudSoulSync, gatewayId: String) async {
        for _ in 0..<3 {
            guard hasPendingLocalPush else { break }
            let progressed = await pushLocalState(using: sync, gatewayId: gatewayId, baseRevision: syncedRevision)
            if !progressed { break }
        }
    }

    @discardableResult
    private func pushLocalState(
        using sync: any DesktopCloudSoulSync,
        gatewayId: String,
        baseRevision: Int64
    ) async -> Bool {
        let generation = bindingGeneration
        let local = soulStore.state
        let contentBeforePut = soulStore.currentContent
        let request = AmberControl.SoulPutRequest(
            displayName: local.displayName,
            tagline: local.tagline,
            soulMarkdown: local.soulMarkdown,
            isDefault: local.isDefault,
            updatedAtMs: local.updatedAtMs,
            source: local.source,
            baseRevision: baseRevision,
            userAddressing: local.userAddressing,
            avatarPresetId: local.avatarPresetId
        )
        do {
            let outcome = try await sync.putSoul(request)
            guard generation == bindingGeneration else { return false }
            switch outcome {
            case .accepted(let confirmed):
                if soulStore.currentContent == contentBeforePut {
                    try soulStore.applyRemote(confirmed)
                    setOriginGatewayId(confirmed.isDefault ? nil : gatewayId)
                    markPendingLocalPush(false)
                } else {
                    markPendingLocalPush(true)
                }
                setSyncedRevision(confirmed.revision, for: gatewayId)
                lastSyncError = nil
                return true
            case .conflict(let current):
                // 409: keep local draft in independent conflictBackup slot, adopt cloud, clear pending.
                try soulStore.saveConflictBackup(soulStore.makeDraft(reason: "云端人设已在其他设备更新，已为你保留本机版本"))
                try soulStore.applyRemote(current)
                setSyncedRevision(current.revision, for: gatewayId)
                setOriginGatewayId(current.isDefault ? nil : gatewayId)
                markPendingLocalPush(false)
                lastSyncError = nil
                return true
            case .badRequest(let message):
                // 400: clear pendingPush and log to prevent infinite retry loop.
                guard soulStore.currentContent == contentBeforePut else { return false }
                if baseRevision == 0 { defaults.set(gatewayId, forKey: Self.rejectedSeedGatewayKey) }
                desktopSoulSyncLogger.warning("Soul PUT rejected with 400 (\(message, privacy: .public)); clearing pendingPush")
                markPendingLocalPush(false)
                lastSyncError = message
                return false
            }
        } catch is CancellationError {
            return false
        } catch DesktopCloudError.unauthorized {
            guard generation == bindingGeneration else { return false }
            lastSyncError = DesktopCloudError.unauthorized.localizedDescription
            onUnauthorized?()
            return false
        } catch {
            guard generation == bindingGeneration else { return false }
            // Network / transient error: keep pendingPush for retry on next reconcile.
            lastSyncError = error.localizedDescription
            return false
        }
    }
}
