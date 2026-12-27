import Foundation
import XCTest
@preconcurrency import Shared
@testable import iosApp

@MainActor
final class IOSMemoryPersistenceTests: XCTestCase {
    func testMemoryAndWikiRedactBeforeListAndPageSlicing() throws {
        try withIsolatedPersistence { store, _ in
            store.load()
            let suite = "MemoryToolRedaction-\(UUID())"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let settings = IOSSharedSettingsStore(userDefaults: defaults)
            settings.setMemoryRuntimeEnabled(core: true, shortTerm: true, longTerm: true)
            let secret = "sk-LEAKfixture000000000000"
            let content = String(repeating: "a", count: 492) + " " + secret
            IosMemoryFactory.shared.replaceAll(records: [makeRecord(id: 1, content: content)])
            XCTAssertTrue(store.persist(previousRecords: []))
            let path = "notes/fixture.md"
            let note = "fixture " + String(repeating: "a", count: 99) + " \(secret) visible"
            _ = try store.wikiNotes.edit(path: path, content: note, expectedRevision: "", reason: "token=LEAKreason")
            let page = try XCTUnwrap(store.wikiPages(runtime: settings.agentRuntime)[path])
            let offset = try XCTUnwrap(page.range(of: secret)).lowerBound
            let requests: [[String: Any]] = [
                ["action": "list"], ["action": "read", "id": 1], ["action": "search"],
                ["action": "wiki_history", "path": path], ["action": "wiki_search", "query": "fixture"],
                ["action": "wiki_read", "path": path, "offset": page.distance(from: page.startIndex, to: offset) + 3]
            ]
            for args in requests {
                let output = IOSMemoryToolExecutor.execute(input: IOSWorkspaceStore.json(args), runtime: settings.agentRuntime,
                                                          writePolicy: .allow, persistence: store)
                let result = try XCTUnwrap(ChatToolCallParsing.jsonObject(output))
                XCTAssertEqual(result["ok"] as? Bool, true)
                XCTAssertFalse(output.contains("LEAK"), "\(args)")
                if args["action"] as? String == "wiki_read" {
                    XCTAssertTrue((result["content"] as? String)?.contains("visible") == true)
                } else {
                    XCTAssertTrue(output.contains("[REDA"), "\(args)")
                }
            }
            XCTAssertEqual(store.records.first?.content, content)
            XCTAssertEqual(store.wikiNotes.current(path: path)?.content, note)
        }
    }

    func testEditNeedsConsentWhenShortTermOrSensitiveBecomesSyncEligible() throws {
        try withIsolatedPersistence { store, _ in
            store.load()
            let suite = "MemoryConsent-\(UUID())"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let settings = IOSSharedSettingsStore(userDefaults: defaults)
            settings.setMemoryRuntimeEnabled(core: true, shortTerm: true, longTerm: true)
            @MainActor func call(_ args: [String: Any], approval: Int64? = nil) throws -> [String: Any] {
                let output = IOSMemoryToolExecutor.execute(input: IOSWorkspaceStore.json(args), runtime: settings.agentRuntime,
                                                          writePolicy: .allow, expectedUpdatedAt: approval, persistence: store)
                return try XCTUnwrap(ChatToolCallParsing.jsonObject(output))
            }
            for (scope, text, destination) in [("short_term", "临时偏好", "long_term"),
                                                ("short_term", "临时日程", "core"), ("core", "密码提醒", "core")] {
                XCTAssertEqual(try call(["action": "create", "scope": scope, "content": text])["ok"] as? Bool, true)
                let row = try XCTUnwrap(store.records.first { $0.content == text })
                var edit: [String: Any] = ["action": "edit", "id": Int(row.id), "scope": destination]
                if scope == "core" { edit["content"] = "新偏好" }
                var local = edit
                local["local_only"] = true
                XCTAssertFalse(IOSMemoryToolExecutor.requiresPrivacyConfirmation(input: IOSWorkspaceStore.json(local), persistence: store))
                XCTAssertTrue(IOSMemoryToolExecutor.requiresPrivacyConfirmation(input: IOSWorkspaceStore.json(edit), persistence: store))
                XCTAssertEqual(try call(edit)["status"] as? String, "requires_user_action")
                XCTAssertFalse(store.dirtySyncRecords().contains { $0.localId == row.id })
                XCTAssertEqual(store.records.first { $0.id == row.id }?.updatedAt, row.updatedAt)
                XCTAssertEqual(try call(edit, approval: row.updatedAt)["ok"] as? Bool, true)
                XCTAssertTrue(store.dirtySyncRecords().contains { $0.localId == row.id })
            }
        }
    }

    func testRejectedMemorySyncSurvivesReloadUntilNewEdit() throws {
        try withIsolatedPersistence { store, url in
            store.load()
            let suite = "MemoryRejection-\(UUID())"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let settings = IOSSharedSettingsStore(userDefaults: defaults)
            settings.setMemoryRuntimeEnabled(core: true, shortTerm: true, longTerm: true)
            @MainActor func sync(_ action: String, _ target: IOSMemoryPersistence) throws -> String {
                let output = IOSMemoryToolExecutor.execute(input: IOSWorkspaceStore.json(["action": action, "id": 1]),
                                                          runtime: settings.agentRuntime, writePolicy: .allow, persistence: target)
                return try XCTUnwrap(ChatToolCallParsing.jsonObject(output)?["sync"] as? String)
            }
            IosMemoryFactory.shared.replaceAll(records: [makeRecord(id: 1, content: "fixture")])
            XCTAssertTrue(store.persist(previousRecords: []))
            let first = try XCTUnwrap(store.dirtySyncRecords().first)
            try store.applySyncBatchResults([.init(opId: "1", uid: first.uid, status: "applied", rev: 2)], sentByOpId: ["1": first])
            _ = try sync("pin", store)
            let next = try XCTUnwrap(store.dirtySyncRecords().first)
            let rejected = IOSCloudMemoryBatchOpResult(opId: "2", uid: next.uid, status: "rejected", rev: 2)
            try store.applySyncBatchResults([rejected], sentByOpId: ["2": next])
            let reloaded = IOSMemoryPersistence(fileURL: url)
            reloaded.load()
            XCTAssertTrue(reloaded.dirtySyncRecords().isEmpty)
            XCTAssertEqual(reloaded.syncMeta(for: 1)?.syncedRev, 2)
            XCTAssertEqual(reloaded.syncMeta(for: 1)?.rejected, true)
            XCTAssertEqual(try sync("pin", reloaded), "failed")
            XCTAssertNotEqual(try sync("unpin", reloaded), "failed")
            XCTAssertEqual(reloaded.syncMeta(for: 1)?.rejected, false)
            try reloaded.applySyncBatchResults([rejected], sentByOpId: ["2": next])
            XCTAssertNotEqual(try sync("unpin", reloaded), "failed")
            XCTAssertEqual(reloaded.dirtySyncRecords().count, 1)
            let retry = try XCTUnwrap(reloaded.dirtySyncRecords().first)
            try reloaded.applySyncBatchResults([.init(opId: "3", uid: retry.uid, status: "rejected", rev: 2)], sentByOpId: ["3": retry])
            XCTAssertEqual(try sync("unpin", reloaded), "failed")
            try reloaded.markUnsyncedRecordsDirtyAfterReset(knownCloudUids: [])
            let resend = try XCTUnwrap(reloaded.dirtySyncRecords().first)
            try reloaded.applySyncBatchResults([.init(opId: "4", uid: resend.uid, status: "applied", rev: 3)], sentByOpId: ["4": resend])
            XCTAssertEqual(reloaded.syncMeta(for: 1)?.rejected, false)
            XCTAssertEqual(reloaded.syncMeta(for: 1)?.syncedRev, 3)
        }
    }

    func testArchiveBatchReloadWikiRestoreAndConflicts() throws {
        try withIsolatedPersistence { store, url in
            store.load()
            let defaults = try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString))
            let settings = IOSSharedSettingsStore(userDefaults: defaults)
            settings.setMemoryRuntimeEnabled(core: true, shortTerm: true, longTerm: true)
            let runtime = settings.agentRuntime
            @MainActor func call(_ args: [String: Any], _ target: IOSMemoryPersistence) throws -> [String: Any] {
                let output = IOSMemoryToolExecutor.execute(input: IOSWorkspaceStore.json(args), runtime: runtime,
                                                          writePolicy: .allow, persistence: target)
                return try XCTUnwrap(ChatToolCallParsing.jsonObject(output))
            }
            let schema = try XCTUnwrap(IOSMemoryToolExecutor.declaration().parametersJsonSchema())
            XCTAssertTrue(schema.contains("unarchive"))
            XCTAssertTrue(schema.contains("wiki_history"))
            let rows = (1...30).map { makeRecord(id: Int32($0), content: "fixture-memory-\($0)") }
            IosMemoryFactory.shared.replaceAll(records: rows)
            XCTAssertTrue(store.persist(previousRecords: []))
            let uid = try XCTUnwrap(store.syncMeta(for: 1)?.uid)
            let future: Int64 = 4_102_444_800_000
            XCTAssertEqual(try call(["action":"edit","id":1,"pinned":true,"scope":"long_term",
                                     "confidence":0.75,"expiresAt":1], store)["ok"] as? Bool, true)
            _ = try call(["action":"edit","id":2,"expiresAt":future], store)
            _ = try call(["action":"pin","id":3], store)
            XCTAssertTrue(store.records[2].pinned)
            _ = try call(["action":"unpin","id":3], store)
            XCTAssertFalse(store.records[2].pinned)
            _ = try store.wikiNotes.edit(path: "index.md", content: "manual", expectedRevision: "", reason: "fixture")
            let items = rows.map { ["id": Int($0.id)] }
            let archive: [String: Any] = ["action": "archive", "items": items]
            for invalid in [[], items + items, [["id": 1], ["id": 1]]] {
                XCTAssertEqual(try call(["action": "archive", "items": invalid], store)["ok"] as? Bool, false)
            }
            _ = try call(["action": "archive", "items": items, "dry_run": true], store)
            XCTAssertFalse(store.records.contains(where: \.archived))
            let result = try call(archive, store)
            XCTAssertEqual((result["results"] as? [[String: Any]])?.count, 30)
            let version = store.revision
            let repeated = try call(archive, store)
            XCTAssertEqual((repeated["results"] as? [[String: Any]])?.first?["status"] as? String, "unchanged")
            XCTAssertEqual(store.revision, version)
            let reloaded = IOSMemoryPersistence(fileURL: url)
            reloaded.load()
            XCTAssertEqual(try call(["action":"list"], reloaded)["count"] as? Int, 0)
            XCTAssertEqual(try call(["action":"list","state":"archived"], reloaded)["count"] as? Int, 30)
            XCTAssertEqual(try call(["action":"search","state":"archived","query":"fixture"], reloaded)["count"] as? Int, 10)
            XCTAssertEqual(try call(["action":"unarchive","id":1,"revision":1], reloaded)["status"] as? String, "conflict")
            XCTAssertFalse(reloaded.wikiPages(runtime: runtime).values.joined().contains("fixture-memory"))
            XCTAssertEqual(reloaded.wikiNotes.history(path: "index.md").first?.content, "manual")
            XCTAssertEqual(try call(["action":"unarchive","items":items], reloaded)["ok"] as? Bool, true)
            reloaded.load()
            XCTAssertEqual(reloaded.records.map(\.content), rows.map(\.content))
            XCTAssertFalse(reloaded.records.contains(where: \.archived))
            XCTAssertEqual(reloaded.syncMeta(for: 1)?.uid, uid)
            XCTAssertNil(reloaded.records[0].expiresAt)
            XCTAssertTrue(reloaded.records[0].pinned)
            XCTAssertEqual(reloaded.records[0].scope, .longTerm)
            XCTAssertEqual(reloaded.records[0].confidence, 0.75)
            XCTAssertEqual(reloaded.records[1].expiresAt?.int64Value, future)
            XCTAssertEqual(try call(["action":"delete","id":1], reloaded)["effect"] as? String, "archive")
            IosMemoryFactory.shared.deleteMemory(id: 2)
            XCTAssertTrue(reloaded.persist(previousRecords: reloaded.records))
            XCTAssertEqual(try call(["action":"unarchive","id":2], reloaded)["status"] as? String, "not_found")
        }
    }

    func testToolMergeRetainsTargetArchivesSourcesAndHonorsPrivateMetadata() throws {
        try withIsolatedPersistence { store, url in
            store.load()
            let suite = "MemoryMerge-\(UUID())"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let settings = IOSSharedSettingsStore(userDefaults: defaults)
            settings.setMemoryRuntimeEnabled(core: true, shortTerm: true, longTerm: true)
            let runtime = settings.agentRuntime
            @MainActor func call(_ args: [String: Any], approval: Int64? = nil) throws -> [String: Any] {
                let text = IOSMemoryToolExecutor.execute(input: IOSWorkspaceStore.json(args), runtime: runtime,
                                                         writePolicy: .allow, expectedUpdatedAt: approval, persistence: store)
                return try XCTUnwrap(ChatToolCallParsing.jsonObject(text))
            }
            let schema = try XCTUnwrap(IOSMemoryToolExecutor.declaration().parametersJsonSchema())
            XCTAssertTrue(schema.contains("merge"))
            XCTAssertTrue(schema.contains("local_only"))
            IosMemoryFactory.shared.replaceAll(records: [makeRecord(id: 1, content: "one"), makeRecord(id: 2, content: "two")])
            XCTAssertTrue(store.persist(previousRecords: []))
            let uid = try XCTUnwrap(store.syncMeta(for: 1)?.uid)
            let create = try call(["action":"create", "content":"private", "local_only":true])
            let privateRow = try XCTUnwrap(create["memory"] as? [String: Any])
            let privateID = try XCTUnwrap(privateRow["id"] as? Int)
            XCTAssertEqual(privateRow["local_only"] as? Bool, true)
            let privateEdit: [String: Any] = ["action":"edit", "id":privateID, "local_only":false]
            XCTAssertTrue(IOSMemoryToolExecutor.requiresPrivacyConfirmation(
                input: IOSWorkspaceStore.json(privateEdit), persistence: store))
            XCTAssertEqual(try call(privateEdit)["status"] as? String, "requires_user_action")
            XCTAssertTrue(store.isLocalOnly(id: Int32(privateID)))
            let items = [["id":1], ["id":2], ["id":privateID]]
            let merge: [String: Any] = ["action":"merge", "items":items]
            XCTAssertFalse(try XCTUnwrap(call(merge)["ok"] as? Bool))
            XCTAssertFalse(store.records.contains(where: \.archived))
            let edit = try call(["action":"edit", "id":1, "local_only":true, "kind":"routine",
                                 "expiresAt":NSNull(), "confidence":0.5])
            XCTAssertEqual((edit["memory"] as? [String:Any])?["local_only"] as? Bool, true)
            let before = store.revision
            XCTAssertEqual(try call(["action":"edit", "id":1, "tags":["x"], "content":"ignored"])["status"] as? String, "unsupported")
            let stale = try call(["action":"merge", "items":[["id":1], ["id":2, "revision":0]]])
            XCTAssertEqual((stale["results"] as? [[String:Any]])?.last?["status"] as? String, "conflict")
            XCTAssertEqual(try call(["action":"merge","items":[["id":1],["id":99]]])["ok"] as? Bool, false)
            _ = try call(["action":"merge","items":items,"dry_run":true])
            XCTAssertEqual(store.revision, before)
            let result = try call(merge)
            XCTAssertEqual(result["ok"] as? Bool, true)
            XCTAssertEqual((result["results"] as? [[String: Any]])?.count, 3)
            XCTAssertEqual(store.revision, before + 1)
            _ = try call(merge)
            XCTAssertEqual(store.revision, before + 1)
            let reloaded = IOSMemoryPersistence(fileURL: url)
            reloaded.load()
            let target = try XCTUnwrap(reloaded.records.first { $0.id == 1 })
            XCTAssertEqual(reloaded.syncMeta(for: 1)?.uid, uid)
            XCTAssertEqual(target.content, "one\ntwo\nprivate")
            XCTAssertEqual(target.kind, .routine)
            XCTAssertEqual(target.confidence, 0.5)
            XCTAssertTrue(reloaded.isLocalOnly(id: 1))
            XCTAssertFalse(target.archived)
            XCTAssertEqual(target.supersedesIds.map { Int(truncating: $0) }, [2, privateID])
            XCTAssertEqual(reloaded.records.filter(\.archived).map(\.content), ["two","private"])
            XCTAssertTrue(reloaded.tombstones.isEmpty)
            let release: [String: Any] = ["action":"edit", "id":1, "local_only":false]
            XCTAssertEqual(try call(release, approval: target.updatedAt)["ok"] as? Bool, true)
            XCTAssertFalse(store.isLocalOnly(id: 1))
            XCTAssertTrue(store.syncMeta(for: 1)?.dirty == true)
        }
    }

    func testPersistedAddAndDeleteSurviveSequentialRestarts() throws {
        try withIsolatedPersistence { persistence, _ in
            persistence.load()
            let previousRecords = IosMemoryFactory.shared.snapshotRecords()
            let record = IosMemoryFactory.shared.addMemory(
                scope: .core,
                kind: .note,
                content: "persistence-round-trip",
                assistantId: IosMemoryFactory.shared.GLOBAL_MEMORY_ID
            )

            XCTAssertTrue(persistence.persist(previousRecords: previousRecords))
            IosMemoryFactory.shared.replaceAll(records: [])

            persistence.load()

            XCTAssertEqual(persistence.loadState, .loaded)
            XCTAssertEqual(persistence.records.map(\.content), ["persistence-round-trip"])
            XCTAssertEqual(IosMemoryFactory.shared.getAllRecords().map(\.content), ["persistence-round-trip"])

            let reloadedRecords = IosMemoryFactory.shared.snapshotRecords()
            IosMemoryFactory.shared.deleteMemory(id: record.id)
            XCTAssertTrue(persistence.persist(previousRecords: reloadedRecords))

            IosMemoryFactory.shared.replaceAll(records: [record])
            persistence.load()

            XCTAssertEqual(persistence.loadState, .loaded)
            XCTAssertTrue(persistence.records.isEmpty)
            XCTAssertTrue(IosMemoryFactory.shared.getAllRecords().isEmpty)
        }
    }

    func testLoadMissingFilePublishesCurrentEmptyStore() throws {
        try withIsolatedPersistence { persistence, _ in
            IosMemoryFactory.shared.replaceAll(records: [makeRecord(id: 1, content: "stale-memory")])
            persistence.load()

            XCTAssertEqual(persistence.loadState, .missing)
            XCTAssertTrue(persistence.records.isEmpty)
            XCTAssertTrue(IosMemoryFactory.shared.getAllRecords().isEmpty)
        }
    }

    func testUnreadableFileBlocksOverwriteAndPreservesBytes() throws {
        try withIsolatedPersistence(initialData: Data("not-json".utf8)) { persistence, fileURL in
            persistence.load()
            XCTAssertEqual(persistence.loadState, .unreadable)

            let previousRecords = IosMemoryFactory.shared.snapshotRecords()
            IosMemoryFactory.shared.addMemory(
                scope: .core,
                kind: .note,
                content: "must-not-overwrite-corrupt-file",
                assistantId: IosMemoryFactory.shared.GLOBAL_MEMORY_ID
            )

            XCTAssertFalse(persistence.persist(previousRecords: previousRecords))
            XCTAssertEqual(try Data(contentsOf: fileURL), Data("not-json".utf8))
            XCTAssertEqual(IosMemoryFactory.shared.getAllRecords().count, previousRecords.count)
        }
    }

    func testOutOfRangePersistedIdsAreUnreadableAndPreserveBytes() throws {
        let fixtures = [
            #"[{"id":2147483648,"content":"bad-id","scope":"core","kind":"note","assistantId":"__global__"}]"#,
            #"[{"id":1,"content":"bad-link","scope":"core","kind":"note","assistantId":"__global__","supersedesIds":[-2147483649]}]"#,
        ]
        for fixture in fixtures {
            let originalData = Data(fixture.utf8)
            try withIsolatedPersistence(initialData: originalData) { persistence, fileURL in
                persistence.load()

                XCTAssertEqual(persistence.loadState, .unreadable)
                XCTAssertEqual(try Data(contentsOf: fileURL), originalData)
                XCTAssertFalse(persistence.persist(previousRecords: []))
                XCTAssertEqual(try Data(contentsOf: fileURL), originalData)
            }
        }
    }

    func testWriteFailureRollsBackEntireStore() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("IOSMemoryPersistenceTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let blockingFile = root.appendingPathComponent("not-a-directory")
        try Data("block".utf8).write(to: blockingFile)
        defer { try? FileManager.default.removeItem(at: root) }

        let originalRecords = IosMemoryFactory.shared.snapshotRecords()
        defer { IosMemoryFactory.shared.replaceAll(records: originalRecords) }
        let existing = makeRecord(id: 1, content: "existing")
        IosMemoryFactory.shared.replaceAll(records: [existing])
        let persistence = IOSMemoryPersistence(fileURL: blockingFile.appendingPathComponent("memories.json"))
        persistence.load()
        persistence.refresh()

        IosMemoryFactory.shared.addMemory(
            scope: .core,
            kind: .note,
            content: "new",
            assistantId: IosMemoryFactory.shared.GLOBAL_MEMORY_ID
        )

        XCTAssertFalse(persistence.persist(previousRecords: [existing]))
        XCTAssertEqual(IosMemoryFactory.shared.getAllRecords().map(\.content), ["existing"])
        XCTAssertEqual(persistence.records.map(\.content), ["existing"])
    }

    func testLegacyRecordDefaultsOptionalFields() throws {
        let legacy = #"[{"id":7,"content":"legacy","scope":"core","kind":"note","assistantId":"__global__"}]"#
        try withIsolatedPersistence(initialData: Data(legacy.utf8)) { persistence, _ in
            persistence.load()

            let record = try XCTUnwrap(persistence.records.first)
            XCTAssertEqual(persistence.loadState, .loaded)
            XCTAssertEqual(record.content, "legacy")
            XCTAssertTrue(record.sourceMessageIds.isEmpty)
            XCTAssertTrue(record.supersedesIds.isEmpty)
            XCTAssertEqual(record.confidence, 1)
            XCTAssertFalse(record.pinned)
            XCTAssertFalse(record.archived)
        }
    }

    func testPersistBeforeLoadCannotOverwriteExistingFile() throws {
        let originalData = Data(#"[{"id":7,"content":"existing","scope":"core","kind":"note","assistantId":"__global__"}]"#.utf8)
        try withIsolatedPersistence(initialData: originalData) { persistence, fileURL in
            let previousRecords = IosMemoryFactory.shared.snapshotRecords()
            IosMemoryFactory.shared.addMemory(
                scope: .core,
                kind: .note,
                content: "premature-write",
                assistantId: IosMemoryFactory.shared.GLOBAL_MEMORY_ID
            )

            XCTAssertFalse(persistence.persist(previousRecords: previousRecords))
            XCTAssertEqual(try Data(contentsOf: fileURL), originalData)
            XCTAssertEqual(persistence.loadState, .notLoaded)
            XCTAssertEqual(IosMemoryFactory.shared.getAllRecords().map(\.content), previousRecords.map(\.content))
        }
    }

    func testTopicFieldsSurviveRoundTrip() throws {
        try withIsolatedPersistence { persistence, _ in
            persistence.load()
            let previousRecords = IosMemoryFactory.shared.snapshotRecords()
            IosMemoryFactory.shared.upsertTopicRecord(
                title: "咖啡偏好",
                summary: "手冲为主",
                memberIds: [3, 7].map { KotlinInt(value: Int32($0)) }
            )
            XCTAssertTrue(persistence.persist(previousRecords: previousRecords))
            IosMemoryFactory.shared.replaceAll(records: [])

            persistence.load()

            let topic = try XCTUnwrap(persistence.records.first)
            XCTAssertEqual(topic.kind, .topic)
            XCTAssertEqual(topic.topicTitle, "咖啡偏好")
            XCTAssertEqual(topic.memberIds.map { Int(truncating: $0) }, [3, 7])
            XCTAssertEqual(topic.content, "手冲为主")
        }
    }

    private func withIsolatedPersistence(
        initialData: Data? = nil,
        _ body: (IOSMemoryPersistence, URL) throws -> Void
    ) throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("IOSMemoryPersistenceTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let fileURL = root.appendingPathComponent("memories.json")
        if let initialData {
            try initialData.write(to: fileURL)
        }
        defer { try? FileManager.default.removeItem(at: root) }

        let originalRecords = IosMemoryFactory.shared.snapshotRecords()
        defer { IosMemoryFactory.shared.replaceAll(records: originalRecords) }
        IosMemoryFactory.shared.replaceAll(records: [])

        try body(IOSMemoryPersistence(fileURL: fileURL), fileURL)
    }

    private func makeRecord(id: Int32, content: String) -> MemoryRecord {
        MemoryRecord(
            id: id,
            content: content,
            scope: .core,
            kind: .note,
            assistantId: IosMemoryFactory.shared.GLOBAL_MEMORY_ID,
            sourceConversationId: nil,
            sourceMessageIds: [],
            supersedesIds: [],
            expiresAt: nil,
            confidence: 1,
            pinned: false,
            archived: false,
            createdAt: 1,
            updatedAt: 1,
            lastUsedAt: nil,
            topicTitle: nil,
            memberIds: [], lastReinforcedAt: nil
        )
    }
}
