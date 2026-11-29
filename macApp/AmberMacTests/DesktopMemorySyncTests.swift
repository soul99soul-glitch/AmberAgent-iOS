import Foundation
import XCTest
@preconcurrency import GatewayCore
@testable import AmberMac

private actor FakeDesktopMemorySync: DesktopCloudMemorySync {
    var batchRequests: [MemoryBatchRequest] = []
    var fetchSinceArgs: [Int64] = []
    var nextBatchHandler: (@Sendable (MemoryBatchRequest) throws -> MemoryBatchResponse)?
    var nextFetchHandler: (@Sendable (Int64, Int) throws -> MemoryChangesResponse)?

    func setBatchHandler(_ handler: @escaping @Sendable (MemoryBatchRequest) throws -> MemoryBatchResponse) {
        nextBatchHandler = handler
    }

    func setFetchHandler(_ handler: @escaping @Sendable (Int64, Int) throws -> MemoryChangesResponse) {
        nextFetchHandler = handler
    }

    func pushMemoryBatch(_ request: MemoryBatchRequest) async throws -> MemoryBatchResponse {
        batchRequests.append(request)
        if let handler = nextBatchHandler {
            return try handler(request)
        }
        return MemoryBatchResponse(results: [], memoryRev: 0)
    }

    func fetchMemoryChanges(since: Int64, limit: Int) async throws -> MemoryChangesResponse {
        fetchSinceArgs.append(since)
        if let handler = nextFetchHandler {
            return try handler(since, limit)
        }
        return MemoryChangesResponse(items: [], nextRev: since, hasMore: false, resetRequired: false)
    }
}

@MainActor
final class DesktopMemorySyncTests: XCTestCase {
    private func temporary() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("amber-memsync-" + UUID().uuidString)
    }

    private func isolatedDefaults() -> UserDefaults {
        let suite = "DesktopMemorySyncTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }

    func testLegacyMigrationBackfillsUidAndDirtyAndSyncsWithoutLoop() async throws {
        let dir = temporary()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("memories/memories.json")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let legacyJSON = """
        [
          {"id":1001,"content":"喜欢手冲咖啡","scope":"long_term","kind":"user","assistantId":"__long_term__","createdAt":100,"updatedAt":200},
          {"id":1002,"content":"今天要买牛奶","scope":"short_term","kind":"project","assistantId":"__short_term__","createdAt":100,"updatedAt":200}
        ]
        """
        try Data(legacyJSON.utf8).write(to: url)

        let store = DesktopKnowledgeStore(directory: dir)
        XCTAssertEqual(store.memories.count, 2)
        XCTAssertEqual(store.memories.first(where: { $0.id == 1001 })?.uid, "")

        let defaults = isolatedDefaults()
        let fake = FakeDesktopMemorySync()
        await fake.setBatchHandler { req in
            let results = req.ops.map { op in
                MemoryBatchOpResult(opId: op.opId, uid: op.uid, status: "applied", rev: 5)
            }
            return MemoryBatchResponse(results: results, memoryRev: 5)
        }
        await fake.setFetchHandler { since, _ in
            MemoryChangesResponse(
                items: [
                    SyncMemoryRecord(
                        uid: "cloud-uid-99",
                        rev: 6,
                        scope: "core",
                        kind: "user",
                        content: "云端新增偏好",
                        pinned: true,
                        createdAtMs: 500,
                        updatedAtMs: 600,
                        originDeviceId: "cloud"
                    )
                ],
                nextRev: 6,
                hasMore: false
            )
        }

        var localMutationCallbacks = 0
        let coordinator = DesktopCloudMemoryCoordinator(knowledgeStore: store, defaults: defaults)
        coordinator.debounceDuration = .zero
        coordinator.attach(gatewayId: "gw-1", deviceId: "mac-1", sync: fake)
        let origCallback = store.onLocalMemoryMutation
        store.onLocalMemoryMutation = {
            localMutationCallbacks += 1
            origCallback?()
        }

        await coordinator.syncMemory(trigger: .launch, remoteRevHint: nil)

        // Only long_term record pushed; short_term filtered out.
        let batches = await fake.batchRequests
        XCTAssertEqual(batches.count, 1)
        XCTAssertEqual(batches[0].ops.count, 1)
        XCTAssertEqual(batches[0].ops[0].record?.content, "喜欢手冲咖啡")

        // Local record now has uid, syncedRev=5, dirty=false.
        let migrated = try XCTUnwrap(store.memories.first(where: { $0.id == 1001 }))
        XCTAssertFalse(migrated.uid.isEmpty)
        XCTAssertEqual(migrated.syncedRev, 5)
        XCTAssertFalse(migrated.dirty)

        // Remote record applied via fromSync: NOT dirty, and NO local mutation callback triggered (I2)!
        let remote = try XCTUnwrap(store.memories.first(where: { $0.uid == "cloud-uid-99" }))
        XCTAssertEqual(remote.content, "云端新增偏好")
        XCTAssertEqual(remote.syncedRev, 6)
        XCTAssertFalse(remote.dirty)
        XCTAssertEqual(localMutationCallbacks, 0)
        XCTAssertEqual(coordinator.memoryCursor, 6)
    }

    func testDuplicateConflictRejectedNetworkErrorAndPrivacyFilters() async throws {
        let dir = temporary()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = DesktopKnowledgeStore(directory: dir)
        let defaults = isolatedDefaults()

        var localOnlyRec = DesktopMemoryRecord(content: "仅本机隐私记录")
        localOnlyRec.localOnly = true
        _ = try store.saveMemory(localOnlyRec)
        _ = try store.saveMemory(DesktopMemoryRecord(content: "我的密码是 supersecret123"))
        let dupRec = try store.saveMemory(DesktopMemoryRecord(content: "喜欢拿铁"))
        let conflictRec = try store.saveMemory(DesktopMemoryRecord(content: "旧内容"))
        let rejectedRec = try store.saveMemory(DesktopMemoryRecord(content: "普通内容将被拒绝"))

        let fake = FakeDesktopMemorySync()
        await fake.setBatchHandler { req in
            let results = req.ops.map { op -> MemoryBatchOpResult in
                switch op.uid {
                case dupRec.uid:
                    return MemoryBatchOpResult(
                        opId: op.opId,
                        uid: op.uid,
                        status: "duplicate",
                        rev: 10,
                        canonicalUid: "canonical-latte-uid",
                        current: SyncMemoryRecord(uid: "canonical-latte-uid", rev: 10, scope: "long_term", kind: "note", content: "喜欢拿铁", pinned: true, confidence: 0.9, updatedAtMs: 900)
                    )
                case conflictRec.uid:
                    return MemoryBatchOpResult(
                        opId: op.opId,
                        uid: op.uid,
                        status: "conflict",
                        rev: 11,
                        current: SyncMemoryRecord(uid: op.uid, rev: 11, scope: "long_term", kind: "note", content: "云端胜出内容", updatedAtMs: 950)
                    )
                default:
                    return MemoryBatchOpResult(opId: op.opId, uid: op.uid, status: "rejected", rev: 0, reason: "test_rejected")
                }
            }
            return MemoryBatchResponse(results: results, memoryRev: 11)
        }
        await fake.setFetchHandler { since, _ in
            MemoryChangesResponse(items: [], nextRev: max(since, 11), hasMore: false)
        }

        let coordinator = DesktopCloudMemoryCoordinator(knowledgeStore: store, defaults: defaults)
        coordinator.attach(gatewayId: "gw-2", deviceId: "mac-2", sync: fake)
        await coordinator.syncMemory(trigger: .manualRefresh, remoteRevHint: nil)

        // localOnly & sensitive records MUST NOT be pushed
        let pushedUids = Set((await fake.batchRequests).flatMap { $0.ops.map(\.uid) })
        XCTAssertEqual(pushedUids, Set([dupRec.uid, conflictRec.uid, rejectedRec.uid]))

        // duplicate rewritten to canonicalUid + merged pinned
        let afterDup = try XCTUnwrap(store.memories.first(where: { $0.id == dupRec.id }))
        XCTAssertEqual(afterDup.uid, "canonical-latte-uid")
        XCTAssertEqual(afterDup.syncedRev, 10)
        XCTAssertTrue(afterDup.pinned)
        XCTAssertFalse(afterDup.dirty)

        // conflict overwritten by cloud current
        let afterConflict = try XCTUnwrap(store.memories.first(where: { $0.id == conflictRec.id }))
        XCTAssertEqual(afterConflict.content, "云端胜出内容")
        XCTAssertEqual(afterConflict.syncedRev, 11)
        XCTAssertFalse(afterConflict.dirty)

        // rejected cleared dirty
        let afterRejected = try XCTUnwrap(store.memories.first(where: { $0.id == rejectedRec.id }))
        XCTAssertFalse(afterRejected.dirty)

        // Network error must keep dirty = true
        let netRec = try store.saveMemory(DesktopMemoryRecord(content: "断网时新增"))
        await fake.setBatchHandler { _ in throw DesktopCloudError.unreachable }
        await coordinator.syncMemory(trigger: .manualRefresh, remoteRevHint: nil)
        XCTAssertTrue(try XCTUnwrap(store.memories.first(where: { $0.id == netRec.id })).dirty)
    }

    func testTombstoneSyncAnd30DayPurgeAndResetRequired() async throws {
        let dir = temporary()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = DesktopKnowledgeStore(directory: dir)
        let defaults = isolatedDefaults()

        // Seed a synced record directly via applyRemoteSyncChanges
        try store.applyRemoteSyncChanges([
            SyncMemoryRecord(uid: "uid-del", rev: 3, scope: "long_term", kind: "note", content: "将被删除", updatedAtMs: 1_000)
        ], nowMs: 1_000)
        let localRec = try XCTUnwrap(store.memories.first(where: { $0.uid == "uid-del" }))

        // Local delete converts to tombstone instead of hard delete
        try store.deleteMemory(id: localRec.id)
        XCTAssertTrue(store.memories.isEmpty)
        XCTAssertEqual(store.tombstones.count, 1)
        XCTAssertTrue(store.tombstones[0].dirty)

        let fake = FakeDesktopMemorySync()
        await fake.setBatchHandler { req in
            MemoryBatchResponse(
                results: req.ops.map { MemoryBatchOpResult(opId: $0.opId, uid: $0.uid, status: "applied", rev: 4) },
                memoryRev: 4
            )
        }
        await fake.setFetchHandler { since, _ in
            if since == 0 {
                return MemoryChangesResponse(items: [], nextRev: 4, hasMore: false, resetRequired: false)
            }
            return MemoryChangesResponse(items: [], nextRev: 4, hasMore: false, resetRequired: true)
        }

        let coordinator = DesktopCloudMemoryCoordinator(knowledgeStore: store, defaults: defaults)
        coordinator.attach(gatewayId: "gw-3", deviceId: "mac-3", sync: fake)
        await coordinator.syncMemory(trigger: .manualRefresh, remoteRevHint: nil, nowMs: 10_000)

        let batches = await fake.batchRequests
        XCTAssertEqual(batches.first?.ops.first?.op, "delete")
        XCTAssertEqual(store.tombstones.count, 1)
        XCTAssertFalse(store.tombstones[0].dirty)
        XCTAssertEqual(store.tombstones[0].deletedConfirmedAtMs, 10_000)

        // Purge after 30 days physically removes confirmed tombstone
        let removed = try store.purgeExpiredTombstones(nowMs: 10_000 + MemorySyncContract.localTombstoneRetentionMs + 1)
        XCTAssertEqual(removed, 1)
        XCTAssertTrue(store.tombstones.isEmpty)

        // resetRequired re-dirties local records unknown to cloud and pushes them
        let orphan = try store.saveMemory(DesktopMemoryRecord(content: "重置后云端未知的记录"))
        // Mark it non-dirty as if previously synced before cloud reset
        try store.applySyncBatchResults(
            [MemoryBatchOpResult(opId: "x", uid: orphan.uid, status: "applied", rev: 2)],
            sentByOpId: ["x": orphan],
            nowMs: 20_000
        )
        XCTAssertFalse(try XCTUnwrap(store.memories.first(where: { $0.id == orphan.id })).dirty)

        await coordinator.syncMemory(trigger: .manualRefresh, remoteRevHint: nil, nowMs: 30_000)
        let afterResetBatches = await fake.batchRequests
        XCTAssertTrue(afterResetBatches.last?.ops.contains(where: { $0.uid == orphan.uid && $0.baseRev == 0 }) == true)
    }
}
