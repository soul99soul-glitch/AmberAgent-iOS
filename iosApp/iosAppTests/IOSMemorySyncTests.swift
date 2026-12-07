import Foundation
import XCTest
@preconcurrency import Shared
@testable import iosApp

@MainActor
final class IOSMemorySyncTests: XCTestCase {
    private func makeIsolatedContext(
        initialData: Data? = nil,
        asyncDebouncedWrites: Bool = false,
        transport: @escaping @Sendable (URLRequest, Bool) async throws -> (Data, URLResponse)
    ) throws -> (IOSMemoryPersistence, MacGatewayStore, URL, UserDefaults, [MemoryRecord]) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("IOSMemorySyncTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let fileURL = root.appendingPathComponent("memories.json")
        if let initialData {
            try initialData.write(to: fileURL)
        }

        let originalRecords = IosMemoryFactory.shared.snapshotRecords()
        IosMemoryFactory.shared.replaceAll(records: [])

        let persistence = IOSMemoryPersistence(fileURL: fileURL, asyncDebouncedWrites: asyncDebouncedWrites)
        persistence.load()

        let suite = "IOSMemorySyncTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)

        let store = MacGatewayStore(defaults: defaults, endpointRole: .cloud)
        let client = MacGatewayClient(
            addrs: ["127.0.0.1"],
            port: 47821,
            fingerprint: "fp",
            token: "tok-test",
            transport: transport
        )
        store.configureForTesting(
            connection: MacGatewayConnection(
                gatewayId: "gw-ios-test",
                name: "Cloud",
                addrs: ["127.0.0.1"],
                port: 47821,
                fingerprint: "fp",
                deviceId: "iphone-1"
            ),
            client: client
        )
        return (persistence, store, root, defaults, originalRecords)
    }

    nonisolated private static func httpResponse(url: URL, status: Int, body: Data) -> (Data, URLResponse) {
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
        return (body, response)
    }

    func testLegacyMigrationPushAndPullRespectsI2NoLoopAndFilters() async throws {
        let legacyJSON = """
        [
          {"id":1,"content":"喜欢美式咖啡","scope":"long_term","kind":"user","assistantId":"__long_term__","createdAt":100,"updatedAt":200},
          {"id":2,"content":"今天买牛奶","scope":"short_term","kind":"project","assistantId":"__short_term__","createdAt":100,"updatedAt":200}
        ]
        """

        actor Recorder {
            var pushedOps: [IOSCloudMemoryBatchOp] = []
            var changesCalls: [String] = []
            func appendOps(_ ops: [IOSCloudMemoryBatchOp]) { pushedOps.append(contentsOf: ops) }
            func appendQuery(_ q: String) { changesCalls.append(q) }
        }
        let recorder = Recorder()

        let (persistence, store, root, _, originalRecords) = try makeIsolatedContext(initialData: Data(legacyJSON.utf8)) { request, _ in
            let url = request.url!
            let path = url.path
            if request.httpMethod == "POST", path == "/v2/memory/batch" {
                let req = try JSONDecoder().decode(IOSCloudMemoryBatchRequest.self, from: request.httpBody ?? Data())
                await recorder.appendOps(req.ops)
                let results = req.ops.map {
                    IOSCloudMemoryBatchOpResult(opId: $0.opId, uid: $0.uid, status: "applied", rev: 5)
                }
                let data = try JSONEncoder().encode(IOSCloudMemoryBatchResponse(results: results, memoryRev: 5))
                return Self.httpResponse(url: url, status: 200, body: data)
            }
            if request.httpMethod == "GET", path == "/v2/memory/changes" {
                await recorder.appendQuery(url.query ?? "")
                let page = IOSCloudMemoryChangesResponse(
                    items: [
                        IOSCloudSyncMemory(
                            uid: "cloud-uid-ios-1",
                            rev: 6,
                            scope: "core",
                            kind: "user",
                            content: "云端同步下来的偏好",
                            pinned: true,
                            createdAtMs: 300,
                            updatedAtMs: 400,
                            originDeviceId: "cloud"
                        )
                    ],
                    nextRev: 6,
                    hasMore: false
                )
                return Self.httpResponse(url: url, status: 200, body: try JSONEncoder().encode(page))
            }
            return Self.httpResponse(url: url, status: 404, body: Data("{}".utf8))
        }
        defer {
            IosMemoryFactory.shared.replaceAll(records: originalRecords)
            try? FileManager.default.removeItem(at: root)
        }

        // Default switch is ON.
        XCTAssertTrue(store.isCloudMemorySyncEnabled)

        var mutationNotifications = 0
        await store.syncCloudMemoryIfNeeded(trigger: .launch, observedRev: nil, persistence: persistence, nowMs: 10_000)
        // Rebind to verify fromSync does NOT fire mutation callback (I2).
        persistence.onLocalSyncableMutation = { mutationNotifications += 1 }

        // Only long_term record was pushed; short_term was filtered.
        let pushedOps = await recorder.pushedOps
        XCTAssertEqual(pushedOps.count, 1)
        XCTAssertEqual(pushedOps[0].record?.content, "喜欢美式咖啡")

        let migratedMeta = try XCTUnwrap(persistence.syncMeta(for: 1))
        XCTAssertFalse(migratedMeta.uid.isEmpty)
        XCTAssertEqual(migratedMeta.syncedRev, 5)
        XCTAssertFalse(migratedMeta.dirty)

        // Remote record applied cleanly without dirty or local callback.
        let remoteRecord = try XCTUnwrap(persistence.records.first(where: { $0.content == "云端同步下来的偏好" }))
        let remoteMeta = try XCTUnwrap(persistence.syncMeta(for: remoteRecord.id))
        XCTAssertEqual(remoteMeta.uid, "cloud-uid-ios-1")
        XCTAssertEqual(remoteMeta.syncedRev, 6)
        XCTAssertFalse(remoteMeta.dirty)
        XCTAssertEqual(store.cloudMemoryCursor(), 6)
        XCTAssertEqual(mutationNotifications, 0)
    }

    func testNextBatchRechecksPrivacyAndWithdrawalSurvivesLostAcknowledgement() async throws {
        actor Transport {
            var batches: [[IOSCloudMemoryBatchOp]] = []
            var waitingForRequest: CheckedContinuation<Void, Never>?
            var releaseRequest: CheckedContinuation<Void, Never>?

            func waitForFirstRequest() async {
                if batches.isEmpty {
                    await withCheckedContinuation { waitingForRequest = $0 }
                }
            }

            func completeFirstRequest() { releaseRequest?.resume(); releaseRequest = nil }

            func record(_ ops: [IOSCloudMemoryBatchOp]) async {
                batches.append(ops)
                if batches.count == 1 {
                    waitingForRequest?.resume()
                    waitingForRequest = nil
                    await withCheckedContinuation { releaseRequest = $0 }
                }
            }
        }
        let transport = Transport()
        let (persistence, store, root, _, originalRecords) = try makeIsolatedContext { request, _ in
            let url = try XCTUnwrap(request.url)
            if request.httpMethod == "POST" {
                let ops = try JSONDecoder().decode(IOSCloudMemoryBatchRequest.self, from: try XCTUnwrap(request.httpBody)).ops
                await transport.record(ops)
                let results = ops.map { IOSCloudMemoryBatchOpResult(opId: $0.opId, uid: $0.uid, status: "applied", rev: 9) }
                return Self.httpResponse(url: url, status: 200, body: try JSONEncoder().encode(IOSCloudMemoryBatchResponse(results: results, memoryRev: 9)))
            }
            return Self.httpResponse(url: url, status: 200, body: Data(#"{"items":[],"nextRev":9,"hasMore":false}"#.utf8))
        }
        defer {
            IosMemoryFactory.shared.replaceAll(records: originalRecords)
            try? FileManager.default.removeItem(at: root)
        }
        for i in 0...50 {
            _ = IosMemoryFactory.shared.addMemory(scope: .longTerm, kind: .note, content: "同步记录 \(i)",
                                                 assistantId: IosMemoryFactory.shared.LONG_TERM_MEMORY_ID)
        }
        let isolated = IosMemoryFactory.shared.addMemory(scope: .longTerm, kind: .note, content: "独立助手",
                                                         assistantId: "private-assistant")
        XCTAssertTrue(persistence.persist(previousRecords: []))
        let first = try XCTUnwrap(persistence.records.first)
        let last = persistence.records[50]
        let sentUid = try XCTUnwrap(persistence.syncMeta(for: first.id)).uid
        let withheldUid = try XCTUnwrap(persistence.syncMeta(for: last.id)).uid
        let isolatedUid = try XCTUnwrap(persistence.syncMeta(for: isolated.id)).uid
        let coordinator = IOSCloudMemorySyncCoordinator.forStore(store)
        coordinator.debounceDuration = .seconds(3600)
        let task = Task { await store.syncCloudMemoryIfNeeded(trigger: .manualRefresh, observedRev: nil, persistence: persistence) }
        await transport.waitForFirstRequest()
        // The first request reached the cloud. Its response may disappear after a switch change or process exit.
        persistence.load()
        let prior = persistence.records
        _ = IosMemoryFactory.shared.updateContent(id: first.id, content: "我的密码已更新")
        XCTAssertTrue(persistence.persist(previousRecords: prior))
        XCTAssertTrue(persistence.setLocalOnly(true, for: last.id))
        store.setCloudMemorySyncEnabled(false, persistence: persistence)
        await transport.completeFirstRequest()
        await task.value
        let initial = await transport.batches
        XCTAssertEqual(initial.count, 1)
        XCTAssertEqual(store.cloudMemoryCursor(), 0)

        persistence.load()
        coordinator.setMemorySyncEnabled(true, defaults: store.defaults, gatewayId: store.connection?.gatewayId)
        await store.syncCloudMemoryIfNeeded(trigger: .manualRefresh, observedRev: nil, persistence: persistence)
        let batches = await transport.batches
        let sent = batches.flatMap { $0 }
        XCTAssertFalse(sent.contains { $0.uid == withheldUid || $0.uid == isolatedUid })
        XCTAssertFalse(sent.contains { $0.record?.content == "我的密码已更新" })
        XCTAssertTrue(sent.contains { $0.uid == sentUid && $0.op == "delete" && $0.record == nil })
        XCTAssertEqual(persistence.records.first { $0.id == first.id }?.content, "我的密码已更新")
        XCTAssertNotEqual(persistence.syncMeta(for: first.id)?.uid, sentUid)
    }

    func testPullKeepsPendingEditAndFiltersPrivateCloudRecords() throws {
        let (persistence, _, root, _, originalRecords) = try makeIsolatedContext { _, _ in throw URLError(.badURL) }
        defer {
            IosMemoryFactory.shared.replaceAll(records: originalRecords)
            try? FileManager.default.removeItem(at: root)
        }
        var remote = IOSCloudSyncMemory(uid: "shared", rev: 4, scope: "long_term", kind: "note", content: "共享旧版")
        try persistence.applyRemoteSyncChanges([remote])
        let record = try XCTUnwrap(persistence.records.first)
        let before = persistence.records
        _ = IosMemoryFactory.shared.updateContent(id: record.id, content: "编辑后的新版")
        XCTAssertTrue(persistence.persist(previousRecords: before))
        remote.rev = 5
        try persistence.applyRemoteSyncChanges([
            remote, IOSCloudSyncMemory(uid: "private", rev: 6, scope: "core", kind: "note", content: "我的密码已更换"),
            IOSCloudSyncMemory(uid: "short", rev: 7, scope: "short_term", kind: "note", content: "短期条目")
        ])
        XCTAssertEqual(persistence.records.map(\.content), ["编辑后的新版"])
        XCTAssertEqual(persistence.dirtySyncRecords().first?.baseRev, 4)
        try persistence.markUnsyncedRecordsDirtyAfterReset(knownCloudUids: [])
        XCTAssertEqual(persistence.dirtySyncRecords().first?.baseRev, 4)
    }

    func testFailedPageWriteKeepsCursorForRetry() async throws {
        let (persistence, store, root, _, originalRecords) = try makeIsolatedContext(asyncDebouncedWrites: true) { request, _ in
            let item = IOSCloudSyncMemory(uid: "disk-test", rev: 12, scope: "core", kind: "note", content: "磁盘恢复后可读")
            let page = IOSCloudMemoryChangesResponse(items: [item], nextRev: 12, hasMore: false)
            return Self.httpResponse(url: try XCTUnwrap(request.url), status: 200, body: try JSONEncoder().encode(page))
        }
        defer {
            IosMemoryFactory.shared.replaceAll(records: originalRecords)
            try? FileManager.default.removeItem(at: root)
        }
        let file = root.appendingPathComponent("memories.json")
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: true)
        await store.syncCloudMemoryIfNeeded(trigger: .manualRefresh, observedRev: nil, persistence: persistence)
        XCTAssertEqual(store.cloudMemoryCursor(), 0)
        XCTAssertTrue(persistence.records.isEmpty)
        try FileManager.default.removeItem(at: file)
        await store.syncCloudMemoryIfNeeded(trigger: .manualRefresh, observedRev: nil, persistence: persistence)
        XCTAssertEqual(store.cloudMemoryCursor(), 12)
        let reopened = IOSMemoryPersistence(fileURL: file)
        reopened.load()
        XCTAssertEqual(reopened.records.first?.content, "磁盘恢复后可读")
    }

    func testDuplicateConflictLocalOnlySensitiveTombstoneAndResetRequired() async throws {
        actor MockServer {
            var pushedUids: [String] = []
            var pushedOps: [String] = []
            var mode: String = "mixed"
            var dupUid: String = ""
            var conflictUid: String = ""

            func configure(dupUid: String, conflictUid: String) {
                self.dupUid = dupUid
                self.conflictUid = conflictUid
            }

            func setMode(_ mode: String, clearPushed: Bool = false) {
                self.mode = mode
                if clearPushed { pushedUids.removeAll() }
            }

            func recordBatch(_ ops: [IOSCloudMemoryBatchOp]) -> (mode: String, dupUid: String, conflictUid: String) {
                pushedUids.append(contentsOf: ops.map(\.uid))
                pushedOps.append(contentsOf: ops.map(\.op))
                return (mode, dupUid, conflictUid)
            }

            func currentMode() -> String { mode }
        }
        let server = MockServer()

        let (persistence, store, root, _, originalRecords) = try makeIsolatedContext { request, _ in
            let url = request.url!
            let path = url.path
            if request.httpMethod == "POST", path == "/v2/memory/batch" {
                let req = try JSONDecoder().decode(IOSCloudMemoryBatchRequest.self, from: request.httpBody ?? Data())
                let state = await server.recordBatch(req.ops)
                if state.mode == "network_error" {
                    throw URLError(.notConnectedToInternet)
                }

                let results = req.ops.map { op -> IOSCloudMemoryBatchOpResult in
                    if op.op == "delete" {
                        return IOSCloudMemoryBatchOpResult(opId: op.opId, uid: op.uid, status: "applied", rev: 13)
                    }
                    if op.uid == state.dupUid {
                        return IOSCloudMemoryBatchOpResult(
                            opId: op.opId,
                            uid: op.uid,
                            status: "duplicate",
                            rev: 10,
                            canonicalUid: "canonical-ios-uid",
                            current: IOSCloudSyncMemory(uid: "canonical-ios-uid", rev: 10, scope: "long_term", kind: "note", content: "去重记忆", pinned: true, updatedAtMs: 500)
                        )
                    }
                    if op.uid == state.conflictUid {
                        return IOSCloudMemoryBatchOpResult(
                            opId: op.opId,
                            uid: op.uid,
                            status: "conflict",
                            rev: 11,
                            current: IOSCloudSyncMemory(uid: op.uid, rev: 11, scope: "long_term", kind: "note", content: "云端胜出文本", updatedAtMs: 600)
                        )
                    }
                    return IOSCloudMemoryBatchOpResult(opId: op.opId, uid: op.uid, status: "applied", rev: 12)
                }
                return Self.httpResponse(url: url, status: 200, body: try JSONEncoder().encode(IOSCloudMemoryBatchResponse(results: results, memoryRev: 12)))
            }
            if request.httpMethod == "GET", path == "/v2/memory/changes" {
                let query = url.query ?? ""
                let mode = await server.currentMode()
                if mode == "reset" && !query.contains("since=0") {
                    let page = IOSCloudMemoryChangesResponse(items: [], nextRev: 15, hasMore: false, resetRequired: true)
                    return Self.httpResponse(url: url, status: 200, body: try JSONEncoder().encode(page))
                }
                let page = IOSCloudMemoryChangesResponse(items: [], nextRev: 15, hasMore: false, resetRequired: false)
                return Self.httpResponse(url: url, status: 200, body: try JSONEncoder().encode(page))
            }
            return Self.httpResponse(url: url, status: 404, body: Data("{}".utf8))
        }
        defer {
            IosMemoryFactory.shared.replaceAll(records: originalRecords)
            try? FileManager.default.removeItem(at: root)
        }

        // Create localOnly, sensitive, dup, conflict records
        var prev = IosMemoryFactory.shared.snapshotRecords()
        let localOnlyRec = IosMemoryFactory.shared.addMemory(scope: .longTerm, kind: .note, content: "仅本机不上传", assistantId: IosMemoryFactory.shared.LONG_TERM_MEMORY_ID)
        XCTAssertTrue(persistence.persist(previousRecords: prev))
        XCTAssertTrue(persistence.setLocalOnly(true, for: localOnlyRec.id))

        prev = IosMemoryFactory.shared.snapshotRecords()
        _ = IosMemoryFactory.shared.addMemory(scope: .longTerm, kind: .note, content: "密码是 998877", assistantId: IosMemoryFactory.shared.LONG_TERM_MEMORY_ID)
        XCTAssertTrue(persistence.persist(previousRecords: prev))

        prev = IosMemoryFactory.shared.snapshotRecords()
        let dupRec = IosMemoryFactory.shared.addMemory(scope: .longTerm, kind: .note, content: "去重记忆", assistantId: IosMemoryFactory.shared.LONG_TERM_MEMORY_ID)
        XCTAssertTrue(persistence.persist(previousRecords: prev))

        prev = IosMemoryFactory.shared.snapshotRecords()
        let conflictRec = IosMemoryFactory.shared.addMemory(scope: .longTerm, kind: .note, content: "旧冲突文本", assistantId: IosMemoryFactory.shared.LONG_TERM_MEMORY_ID)
        XCTAssertTrue(persistence.persist(previousRecords: prev))

        let dupUid = try XCTUnwrap(persistence.syncMeta(for: dupRec.id)?.uid)
        let conflictUid = try XCTUnwrap(persistence.syncMeta(for: conflictRec.id)?.uid)
        await server.configure(dupUid: dupUid, conflictUid: conflictUid)

        await store.syncCloudMemoryIfNeeded(trigger: .manualRefresh, observedRev: nil, persistence: persistence, nowMs: 1_000)

        // Only dupRec & conflictRec were pushed; localOnly & sensitive were skipped.
        let initialPushed = await server.pushedUids
        XCTAssertEqual(Set(initialPushed), Set([dupUid, conflictUid]))
        XCTAssertEqual(persistence.syncMeta(for: dupRec.id)?.uid, "canonical-ios-uid")
        XCTAssertEqual(persistence.records.first(where: { $0.id == dupRec.id })?.pinned, true)
        XCTAssertEqual(persistence.records.first(where: { $0.id == conflictRec.id })?.content, "云端胜出文本")

        // Delete synced record -> becomes dirty tombstone -> sync pushes "delete" -> confirmed -> purged after 30 days.
        prev = IosMemoryFactory.shared.snapshotRecords()
        IosMemoryFactory.shared.deleteMemory(id: conflictRec.id)
        XCTAssertTrue(persistence.persist(previousRecords: prev))
        XCTAssertTrue(persistence.records.allSatisfy { $0.id != conflictRec.id })
        XCTAssertEqual(persistence.tombstones.count, 1)
        XCTAssertTrue(persistence.tombstones[0].dirty)

        await store.syncCloudMemoryIfNeeded(trigger: .manualRefresh, observedRev: nil, persistence: persistence, nowMs: 2_000)
        let pushedOps = await server.pushedOps
        XCTAssertTrue(pushedOps.contains("delete"))
        XCTAssertEqual(persistence.tombstones.first?.dirty, false)
        XCTAssertEqual(persistence.tombstones.first?.deletedConfirmedAtMs, 2_000)

        let purged = try persistence.purgeExpiredTombstones(nowMs: 2_000 + 30 * 24 * 60 * 60 * 1_000 + 1)
        XCTAssertEqual(purged, 1)
        XCTAssertTrue(persistence.tombstones.isEmpty)

        // resetRequired re-dirties local synced record unknown to cloud and pushes it.
        await server.setMode("reset", clearPushed: true)
        await store.syncCloudMemoryIfNeeded(trigger: .manualRefresh, observedRev: nil, persistence: persistence, nowMs: 5_000)
        let resetPushed = await server.pushedUids
        XCTAssertTrue(resetPushed.contains("canonical-ios-uid"))

        // Network error must keep dirty = true for retry.
        prev = IosMemoryFactory.shared.snapshotRecords()
        let offlineRec = IosMemoryFactory.shared.addMemory(scope: .longTerm, kind: .note, content: "断网时新增iOS记忆", assistantId: IosMemoryFactory.shared.LONG_TERM_MEMORY_ID)
        XCTAssertTrue(persistence.persist(previousRecords: prev))
        await server.setMode("network_error", clearPushed: true)
        await store.syncCloudMemoryIfNeeded(trigger: .manualRefresh, observedRev: nil, persistence: persistence, nowMs: 6_000)
        XCTAssertEqual(persistence.syncMeta(for: offlineRec.id)?.dirty, true)
    }
}
