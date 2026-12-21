import Foundation
import XCTest
@preconcurrency import GatewayCore
@testable import AmberMac

private actor FakeDesktopMemorySync: DesktopCloudMemorySync {
    var batchRequests: [DesktopCloudMemoryBatchRequest] = []
    var fetchSinceArgs: [Int64] = []
    var nextBatchHandler: (@Sendable (DesktopCloudMemoryBatchRequest) async throws -> DesktopCloudMemoryBatchResponse)?
    var nextFetchHandler: (@Sendable (Int64, Int) throws -> DesktopCloudMemoryChangesResponse)?

    func setBatchHandler(_ handler: @escaping @Sendable (DesktopCloudMemoryBatchRequest) async throws -> DesktopCloudMemoryBatchResponse) {
        nextBatchHandler = handler
    }

    func setFetchHandler(_ handler: @escaping @Sendable (Int64, Int) throws -> DesktopCloudMemoryChangesResponse) {
        nextFetchHandler = handler
    }

    func pushMemoryBatch(_ request: DesktopCloudMemoryBatchRequest) async throws -> DesktopCloudMemoryBatchResponse {
        batchRequests.append(request)
        if let handler = nextBatchHandler {
            return try await handler(request)
        }
        return DesktopCloudMemoryBatchResponse(results: [], memoryRev: 0)
    }

    func fetchMemoryChanges(since: Int64, limit: Int) async throws -> DesktopCloudMemoryChangesResponse {
        fetchSinceArgs.append(since)
        if let handler = nextFetchHandler {
            return try handler(since, limit)
        }
        return DesktopCloudMemoryChangesResponse(items: [], nextRev: since, hasMore: false, resetRequired: false)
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
          {"id":1002,"content":"今天要买牛奶","scope":"short_term","kind":"project","assistantId":"__short_term__","createdAt":100,"updatedAt":200},
          {"id":1003,"content":"隔离助手的笔记","scope":"long_term","kind":"note","assistantId":"agent-private","createdAt":100,"updatedAt":200}
        ]
        """
        try Data(legacyJSON.utf8).write(to: url)

        let store = DesktopKnowledgeStore(directory: dir)
        XCTAssertEqual(store.memories.count, 3)
        XCTAssertEqual(store.memories.first(where: { $0.id == 1001 })?.uid, "")

        let defaults = isolatedDefaults()
        let fake = FakeDesktopMemorySync()
        await fake.setBatchHandler { req in
            let results = req.ops.map { op in
                DesktopCloudMemoryBatchOpResult(opId: op.opId, uid: op.uid, status: "applied", rev: 5)
            }
            return DesktopCloudMemoryBatchResponse(results: results, memoryRev: 5)
        }
        await fake.setFetchHandler { since, _ in
            DesktopCloudMemoryChangesResponse(
                items: [
                    DesktopCloudSyncMemory(
                        uid: "cloud-uid-99",
                        rev: 6,
                        scope: "core",
                        kind: "user",
                        content: "云端新增偏好",
                        pinned: true,
                        createdAtMs: 500,
                        updatedAtMs: 600,
                        originDeviceId: "cloud"
                    ),
                    DesktopCloudSyncMemory(uid: "private-legacy", rev: 6, scope: "core", kind: "note", content: "我的密码已修改")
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
        XCTAssertFalse(store.memories.contains { $0.uid == "private-legacy" })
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
            let results = req.ops.map { op -> DesktopCloudMemoryBatchOpResult in
                switch op.uid {
                case dupRec.uid:
                    return DesktopCloudMemoryBatchOpResult(
                        opId: op.opId,
                        uid: op.uid,
                        status: "duplicate",
                        rev: 10,
                        canonicalUid: "canonical-latte-uid",
                        current: DesktopCloudSyncMemory(uid: "canonical-latte-uid", rev: 10, scope: "long_term", kind: "note", content: "喜欢拿铁", pinned: true, confidence: 0.9, updatedAtMs: 900)
                    )
                case conflictRec.uid:
                    return DesktopCloudMemoryBatchOpResult(
                        opId: op.opId,
                        uid: op.uid,
                        status: "conflict",
                        rev: 11,
                        current: DesktopCloudSyncMemory(uid: op.uid, rev: 11, scope: "long_term", kind: "note", content: "云端胜出内容", updatedAtMs: 950)
                    )
                default:
                    return DesktopCloudMemoryBatchOpResult(opId: op.opId, uid: op.uid, status: "rejected", rev: 0, reason: "test_rejected")
                }
            }
            return DesktopCloudMemoryBatchResponse(results: results, memoryRev: 11)
        }
        await fake.setFetchHandler { since, _ in
            DesktopCloudMemoryChangesResponse(items: [], nextRev: max(since, 11), hasMore: false)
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
            DesktopCloudSyncMemory(uid: "uid-del", rev: 3, scope: "long_term", kind: "note", content: "将被删除", updatedAtMs: 1_000)
        ], nowMs: 1_000)
        let localRec = try XCTUnwrap(store.memories.first(where: { $0.uid == "uid-del" }))

        // Local delete converts to tombstone instead of hard delete
        try store.deleteMemory(id: localRec.id)
        XCTAssertTrue(store.memories.isEmpty)
        XCTAssertEqual(store.tombstones.count, 1)
        XCTAssertTrue(store.tombstones[0].dirty)

        let fake = FakeDesktopMemorySync()
        await fake.setBatchHandler { req in
            DesktopCloudMemoryBatchResponse(
                results: req.ops.map { DesktopCloudMemoryBatchOpResult(opId: $0.opId, uid: $0.uid, status: "applied", rev: 4) },
                memoryRev: 4
            )
        }
        await fake.setFetchHandler { since, _ in
            if since == 0 {
                return DesktopCloudMemoryChangesResponse(items: [], nextRev: 4, hasMore: false, resetRequired: false)
            }
            return DesktopCloudMemoryChangesResponse(items: [], nextRev: 4, hasMore: false, resetRequired: true)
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
            [DesktopCloudMemoryBatchOpResult(opId: "x", uid: orphan.uid, status: "applied", rev: 2)],
            sentByOpId: ["x": orphan],
            nowMs: 20_000
        )
        XCTAssertFalse(try XCTUnwrap(store.memories.first(where: { $0.id == orphan.id })).dirty)

        await coordinator.syncMemory(trigger: .manualRefresh, remoteRevHint: nil, nowMs: 30_000)
        let afterResetBatches = await fake.batchRequests
        XCTAssertTrue(afterResetBatches.last?.ops.contains(where: { $0.uid == orphan.uid && $0.baseRev == 2 }) == true)
    }
    func testPrivacyEditsWhileUploadingWithdrawOldUidAndRecheckNextBatch() async throws {
        let directory = temporary()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = DesktopKnowledgeStore(directory: directory)
        let rows = try (0...50).map { try store.saveMemory(DesktopMemoryRecord(content: "偏好条目 \($0)")) }
        let first = rows[0], deferred = rows[50]
        let coordinator = DesktopCloudMemoryCoordinator(knowledgeStore: store, defaults: isolatedDefaults())
        let fake = FakeDesktopMemorySync()
        coordinator.attach(gatewayId: "test", deviceId: "mac", sync: fake)
        await fake.setBatchHandler { request in
            if request.ops.first?.uid == first.uid && request.ops.first?.op == "upsert" {
                try await MainActor.run {
                    var privateFirst = first
                    privateFirst.content = "我的密码已经修改"
                    _ = try store.saveMemory(privateFirst)
                    var privateDeferred = deferred
                    privateDeferred.localOnly = true
                    _ = try store.saveMemory(privateDeferred)
                }
            }
            return DesktopCloudMemoryBatchResponse(results: request.ops.map {
                DesktopCloudMemoryBatchOpResult(opId: $0.opId, uid: $0.uid, status: "applied", rev: 5)
            }, memoryRev: 5)
        }
        await fake.setFetchHandler { _, _ in
            DesktopCloudMemoryChangesResponse(items: [DesktopCloudSyncMemory(uid: first.uid, rev: 5, scope: "long_term", kind: "note", content: first.content)], nextRev: 5, hasMore: false)
        }
        await coordinator.syncMemory(trigger: .manualRefresh, remoteRevHint: nil)
        try store.reload()
        await coordinator.syncMemory(trigger: .manualRefresh, remoteRevHint: nil)
        let ops = await fake.batchRequests.flatMap(\.ops)
        XCTAssertFalse(ops.contains { $0.uid == deferred.uid || $0.record?.content.contains("密码") == true })
        XCTAssertTrue(ops.contains { $0.op == "delete" && $0.uid == first.uid && $0.record == nil })
        XCTAssertEqual(store.memories.first { $0.id == first.id }?.content, "我的密码已经修改")
        XCTAssertFalse(store.memories.contains { $0.uid == first.uid })
        XCTAssertNil(store.loadError)
    }

    func testLostReplyAndConcurrentPullKeepWithdrawalAndNewerEdit() async throws {
        let directory = temporary()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = DesktopKnowledgeStore(directory: directory)
        let sent = try store.saveMemory(DesktopMemoryRecord(content: "原来的偏好"))
        let fake = FakeDesktopMemorySync()
        await fake.setBatchHandler { _ in throw DesktopCloudError.unreachable }
        let coordinator = DesktopCloudMemoryCoordinator(knowledgeStore: store, defaults: isolatedDefaults())
        coordinator.attach(gatewayId: "test", deviceId: "mac", sync: fake)
        await coordinator.syncMemory(trigger: .manualRefresh, remoteRevHint: nil)
        try store.reload()
        var edit = sent
        edit.content = "后来编辑的偏好"
        let newer = try store.saveMemory(edit)
        let remote = DesktopCloudSyncMemory(uid: sent.uid, rev: 3, scope: "long_term", kind: "note", content: sent.content)
        for status in ["conflict", "duplicate", "rejected", "applied"] {
            let ack = DesktopCloudMemoryBatchOpResult(opId: "sent", uid: sent.uid, status: status, rev: 3, canonicalUid: "other", current: remote)
            try store.applySyncBatchResults([ack], sentByOpId: ["sent": sent])
            try store.applyRemoteSyncChanges([remote])
            XCTAssertEqual(store.memories.first?.content, newer.content)
            XCTAssertTrue(store.memories.first?.dirty == true)
        }
        let unconfirmed = try store.saveMemory(DesktopMemoryRecord(content: "曾经发出的新增"))
        await coordinator.syncMemory(trigger: .manualRefresh, remoteRevHint: nil)
        try store.reload()
        try store.deleteMemory(id: unconfirmed.id)
        XCTAssertTrue(store.dirtyRecordsForSync().contains { $0.uid == unconfirmed.uid && $0.syncedRev == 0 && $0.deleted })
    }

    func testResetPageFailureKeepsExpiredCursorUntilReconciliation() async throws {
        let directory = temporary()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = DesktopKnowledgeStore(directory: directory)
        try store.applyRemoteSyncChanges([DesktopCloudSyncMemory(uid: "orphan", rev: 2, scope: "core", kind: "user", content: "之前同步的记录")])
        let defaults = isolatedDefaults()
        defaults.set(5, forKey: "desktop.cloudSelf.memoryCursor.test")
        let fake = FakeDesktopMemorySync()
        await fake.setFetchHandler { since, _ in
            switch since {
            case 5: return DesktopCloudMemoryChangesResponse(items: [], nextRev: 12, hasMore: false, resetRequired: true)
            case 0: return DesktopCloudMemoryChangesResponse(items: [DesktopCloudSyncMemory(uid: "known", rev: 8, scope: "core", kind: "note", content: "已知记录")], nextRev: 8, hasMore: true)
            default: throw DesktopCloudError.unreachable
            }
        }
        let coordinator = DesktopCloudMemoryCoordinator(knowledgeStore: store, defaults: defaults)
        coordinator.attach(gatewayId: "test", deviceId: "mac", sync: fake)
        await coordinator.syncMemory(trigger: .manualRefresh, remoteRevHint: nil)
        XCTAssertEqual(coordinator.memoryCursor, 5)
        await fake.setFetchHandler { since, _ in
            if since == 5 { return DesktopCloudMemoryChangesResponse(items: [], nextRev: 12, hasMore: false, resetRequired: true) }
            return DesktopCloudMemoryChangesResponse(items: [DesktopCloudSyncMemory(uid: "known", rev: 8, scope: "core", kind: "note", content: "已知记录")], nextRev: 12, hasMore: false)
        }
        await coordinator.syncMemory(trigger: .manualRefresh, remoteRevHint: nil)
        let sent = await fake.batchRequests.flatMap(\.ops)
        XCTAssertEqual(sent.map(\.uid), ["orphan"])
        XCTAssertEqual(sent.first?.baseRev, 2)
        XCTAssertEqual(coordinator.memoryCursor, 12)
    }

    func testOldUnauthorizedReplyCannotRevokeSameGatewayAfterReattach() async throws {
        let directory = temporary()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = DesktopKnowledgeStore(directory: directory)
        _ = try store.saveMemory(DesktopMemoryRecord(content: "正在同步"))
        let fake = FakeDesktopMemorySync(), replacement = FakeDesktopMemorySync()
        let coordinator = DesktopCloudMemoryCoordinator(knowledgeStore: store, defaults: isolatedDefaults())
        coordinator.attach(gatewayId: "test", deviceId: "mac", sync: fake)
        var revoked = false
        coordinator.onUnauthorized = { revoked = true }
        await fake.setBatchHandler { _ in
            await coordinator.attach(gatewayId: "test", deviceId: "mac-again", sync: replacement)
            throw DesktopCloudError.unauthorized
        }
        await coordinator.syncMemory(trigger: .manualRefresh, remoteRevHint: nil)
        XCTAssertFalse(revoked)
    }

    func testDisablingSyncDuringFirstBatchStopsRemainingRequests() async throws {
        let directory = temporary()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = DesktopKnowledgeStore(directory: directory)
        for n in 0...50 { _ = try store.saveMemory(DesktopMemoryRecord(content: "记忆条目 \(n)")) }
        let fake = FakeDesktopMemorySync()
        let coordinator = DesktopCloudMemoryCoordinator(knowledgeStore: store, defaults: isolatedDefaults())
        coordinator.attach(gatewayId: "test", deviceId: "mac", sync: fake)
        await fake.setBatchHandler { _ in
            await coordinator.setMemorySyncEnabled(false)
            return DesktopCloudMemoryBatchResponse(results: [], memoryRev: 0)
        }
        await coordinator.syncMemory(trigger: .manualRefresh, remoteRevHint: nil)
        let sent = await fake.batchRequests
        let fetches = await fake.fetchSinceArgs
        XCTAssertEqual(sent.count, 1)
        XCTAssertTrue(fetches.isEmpty)
    }

}

extension DesktopMemorySyncTests {
    func testFullReconciliationPreservesOriginsTombstonesAndBotBoundaries() async throws {
        let dir = temporary()
        defer { try? FileManager.default.removeItem(at: dir) }
        let knowledge = DesktopKnowledgeStore(directory: dir)
        let bots = DesktopSpecialistBotStore()
        knowledge.specialistBots = bots
        let bot = try bots.create(name: "校对", rolePrompt: "校对文章")
        let agent = "bot:" + bot.id
        let local = try knowledge.saveMemory(.init(content: "相同事实", scope: .core))
        _ = try knowledge.executeTool(name: "memory_tool", argumentsJSON: #"{"action":"create","content":"专属偏好","scope":"core"}"#,
                                      owner: bot.conversationID, isSpecialistBot: true)
        let owned = try XCTUnwrap(knowledge.memories.first { $0.agentId == agent })
        XCTAssertThrowsError(try knowledge.executeTool(name: "memory_tool", argumentsJSON: #"{"action":"read","id":\#(owned.id)}"#))
        XCTAssertThrowsError(try knowledge.executeTool(name: "memory_tool", argumentsJSON: #"{"action":"delete","id":\#(local.id)}"#,
                                                      owner: bot.conversationID, isSpecialistBot: true))
        let transport = FakeDesktopMemorySync()
        await transport.setFetchHandler { _, _ in
            .init(items: [
                .init(uid: "other", rev: 3, scope: "core", kind: "note", content: "相同事实", originDeviceId: "phone", originDeviceName: "手机"),
                .init(uid: "bot", rev: 4, scope: "long_term", kind: "note", content: "其他端校对", originDeviceId: "phone", originDeviceName: "手机", agentId: agent),
                .init(uid: "deleted", rev: 5, scope: "long_term", kind: "note", content: "", deleted: true, agentId: agent)
            ], nextRev: 5, hasMore: false)
        }
        let coordinator = DesktopCloudMemoryCoordinator(knowledgeStore: knowledge, defaults: isolatedDefaults())
        coordinator.attach(gatewayId: "g", deviceId: "mac", sync: transport)
        XCTAssertFalse(coordinator.fullSyncEnabled)
        coordinator.setFullSyncEnabled(true)
        await coordinator.syncMemory(trigger: .manualRefresh, remoteRevHint: nil)
        XCTAssertEqual(coordinator.memoryCursor, 5)
        let sent = await transport.batchRequests.flatMap(\.ops)
        XCTAssertTrue(sent.contains { $0.record?.agentId == agent && $0.record?.originDeviceName.isEmpty == false })
        XCTAssertEqual(knowledge.memories.filter { $0.content == "相同事实" }.count, 2)
        let recall = knowledge.memoryContext(query: "").prompt
        XCTAssertTrue(recall.contains("[来自 手机 分身] 相同事实"))
        XCTAssertFalse(recall.contains("校对") || recall.contains("专属偏好"))
        XCTAssertFalse(knowledge.memoryContext(query: "", agentId: agent).prompt.contains("相同事实"))
        XCTAssertEqual(knowledge.tombstones.first { $0.uid == "deleted" }?.agentId, agent)
        var remote = try XCTUnwrap(knowledge.memories.first { $0.uid == "other" })
        remote.content = "本地编辑"
        XCTAssertNil(try knowledge.saveMemory(remote).originDeviceId)
    }
}

extension DesktopMemorySyncTests {
    func testLegacyBotMigrationWithdrawsPublishedUIDsOnlyAfterDurableWrite() throws {
        let dir = temporary()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = DesktopKnowledgeStore(directory: dir)
        let bots = DesktopSpecialistBotStore()
        let bot = try bots.create(name: "校对", rolePrompt: "校对文章")
        var row = DesktopMemoryRecord(content: "旧版偏好", scope: .core)
        row.sourceConversationId = bot.conversationID.uuidString
        let first = try store.saveMemory(row)
        row.content = "未确认回执"
        let second = try store.saveMemory(row)
        try store.markUploadAttempted(for: [second.uid])
        try store.applySyncBatchResults([.init(opId: "a", uid: first.uid, status: "applied", rev: 9)],
                                        sentByOpId: ["a": first])
        let original = store.memories
        let file = dir.appendingPathComponent("memories/memories.json")
        let backup = dir.appendingPathComponent("before.json")
        try FileManager.default.moveItem(at: file, to: backup)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        store.specialistBots = bots
        XCTAssertNotNil(store.loadError)
        XCTAssertEqual(store.memories, original)
        XCTAssertTrue(store.tombstones.isEmpty)
        try FileManager.default.removeItem(at: file)
        try FileManager.default.moveItem(at: backup, to: file)
        try store.reload()
        let saved = DesktopKnowledgeStore(directory: dir)
        XCTAssertEqual(Set(saved.tombstones.map(\.uid)), [first.uid, second.uid])
        XCTAssertTrue(saved.tombstones.allSatisfy { $0.dirty && $0.agentId == "global" && $0.deleted })
        XCTAssertEqual(saved.tombstones.first { $0.uid == first.uid }?.syncedRev, 9)
        XCTAssertEqual(Set((saved.tombstones + saved.memories).map(\.id)).count, 4)
        XCTAssertEqual(saved.memories.count, 2)
        XCTAssertTrue(saved.memories.allSatisfy { $0.agentId == "bot:" + bot.id && $0.dirty && !$0.uploadAttempted
            && $0.syncedRev == 0 && !$0.uid.isEmpty && $0.uid != first.uid && $0.uid != second.uid })
    }

    func testDisablingIncrementalDuringFullSyncDoesNotLoseAcknowledgement() async throws {
        let dir = temporary()
        defer { try? FileManager.default.removeItem(at: dir) }
        let defaults = isolatedDefaults()
        let connection = DesktopCloudConnection(gatewayId: "g", name: "test", addrs: [], port: 1, fingerprint: "fp", deviceId: "mac")
        defaults.set(try JSONEncoder().encode(connection), forKey: "desktop.cloudSelf.connection.v1")
        defaults.set(true, forKey: "cloudFullMemorySyncEnabled.g.mac")
        let tokens = DesktopCloudSelfTests.MemoryTokens()
        tokens.store(key: "cloudSelf.deviceToken", value: "local")
        let knowledge = DesktopKnowledgeStore(directory: dir)
        let row = try knowledge.saveMemory(.init(content: "本机偏好"))
        let transport = FakeDesktopMemorySync()
        let cloud = DesktopCloudSelfStore(settings: DesktopSettings(defaults: defaults, credentials: DesktopMemoryCredentials()),
            searchSettings: DesktopSearchSettings(defaults: defaults), knowledgeStore: knowledge,
            defaults: defaults, tokens: tokens, makeMemorySync: { _, _ in transport })
        await transport.setBatchHandler { [weak cloud] request in
            await cloud?.setMemorySyncEnabled(false)
            return .init(results: request.ops.map { .init(opId: $0.opId, uid: $0.uid, status: "applied", rev: 4) }, memoryRev: 4)
        }
        await cloud.handleSSEFrame(.init(id: "1", event: "memory.sync", data: "{}"))
        XCTAssertFalse(cloud.isMemorySyncEnabled)
        XCTAssertTrue(cloud.cloudFullMemorySyncEnabled && cloud.hasAnyMemorySyncEnabled)
        XCTAssertTrue(defaults.bool(forKey: "cloudFullMemoryReconciled.g.mac"))
        XCTAssertEqual(knowledge.memories.first { $0.uid == row.uid }?.syncedRev, 4)
        XCTAssertTrue(knowledge.dirtyRecordsForSync().isEmpty)
    }
}
