import Foundation
import XCTest
@testable import AmberMac

@MainActor final class DesktopKnowledgeTests: XCTestCase {
    private func temporary() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent("amber-knowledge-" + UUID().uuidString) }
    private let skillMarkdown = """
    ---
    name: review-notes
    description: >
      检查笔记内容
      并核对来源
    allowed-tools: [memory_tool, use_skill]
    ---

    # 检查步骤
    逐条核对笔记与原始来源。
    """

    func testImportRejectsReservedManualNameIgnoringCase() throws {
        let root = temporary()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let source = root.appendingPathComponent("SKILL.md")
        let store = DesktopKnowledgeStore(directory: root)
        for name in ["Amber-Manual", "amber-manual"] {
            try Data(skillMarkdown.replacingOccurrences(of: "review-notes", with: name).utf8).write(to: source)
            XCTAssertThrowsError(try store.importSkill(from: source)) { error in
                XCTAssertTrue(error.localizedDescription.contains("内置手册"))
            }
        }
        XCTAssertTrue(store.skills.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("skills/amber-manual").path))
    }

    func testSkillImportEditEnableDeleteSurvivesRestart() throws {
        let root = temporary()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let source = root.appendingPathComponent("SKILL.md")
        try Data(skillMarkdown.utf8).write(to: source)
        let directory = root.appendingPathComponent("Knowledge")
        let store = DesktopKnowledgeStore(directory: directory)
        XCTAssertEqual(try store.importSkill(from: source), "review-notes")
        XCTAssertEqual(store.skills.first?.allowedTools, ["memory_tool", "use_skill"])
        XCTAssertEqual(store.skills.first?.description, "检查笔记内容 并核对来源")
        XCTAssertFalse(try store.requestContext(query: "").contains("review-notes"))
        XCTAssertThrowsError(try store.executeTool(name: "use_skill", argumentsJSON: #"{"name":"review-notes"}"#))
        try store.setSkillEnabled("review-notes", enabled: true)
        XCTAssertTrue(try store.requestContext(query: "").contains("review-notes"))
        let edited = skillMarkdown.replacingOccurrences(of: "检查步骤", with: "修订步骤")
        try store.saveSkill(name: "review-notes", markdown: edited)
        XCTAssertThrowsError(try store.saveSkill(name: "review-notes", markdown: edited.replacingOccurrences(of: "review-notes", with: "renamed")))
        let restarted = DesktopKnowledgeStore(directory: directory)
        XCTAssertNil(restarted.loadError)
        XCTAssertEqual(restarted.skills.first?.markdown, edited)
        XCTAssertTrue(restarted.skills.first?.enabled == true)
        XCTAssertTrue(try restarted.executeTool(name: "use_skill", argumentsJSON: #"{"name":"review-notes"}"#).contains("修订步骤"))
        XCTAssertThrowsError(try restarted.executeTool(name: "use_skill", argumentsJSON: #"{"name":"review-notes","path":"../secret"}"#))
        try restarted.deleteSkill(name: "review-notes")
        XCTAssertTrue(DesktopKnowledgeStore(directory: directory).skills.isEmpty)
        try restarted.importSkill(from: source)
        XCTAssertFalse(DesktopKnowledgeStore(directory: directory).skills.first?.enabled ?? true)
    }

    func testSoulTextAndSourcePersistWithoutStaleProvenance() throws {
        let directory = temporary()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = DesktopKnowledgeStore(directory: directory)
        try store.saveSoul("# 核心指令\r\n用中文回答。", source: "导入的 SOUL.md")
        let restarted = DesktopKnowledgeStore(directory: directory)
        XCTAssertEqual(restarted.soulMarkdown, "# 核心指令\n用中文回答。")
        XCTAssertEqual(restarted.soulSource, "导入的 SOUL.md")
        XCTAssertTrue(try restarted.requestContext(query: "").contains("用中文回答。"))
        try Data("外部编辑后的指令".utf8).write(to: directory.appendingPathComponent("SOUL.md"))
        try restarted.reload()
        XCTAssertEqual(restarted.soulSource, "本地 SOUL.md")
        XCTAssertThrowsError(try restarted.saveSoul(String(repeating: "大", count: 64_001)))
        XCTAssertEqual(restarted.soulMarkdown, "外部编辑后的指令")
        try restarted.saveSoul("")
        XCTAssertNil(DesktopKnowledgeStore(directory: directory).soulSource)
    }

    func testExistingIOSMemoryJSONKeepsAllProvenanceAndWireFields() throws {
        let directory = temporary()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("memories/memories.json")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let json = #"[{"id":1002,"content":"喜欢中文回答","scope":"long_term","kind":"user","assistantId":"assistant-uuid","sourceConversationId":"conversation-id","sourceMessageIds":["message-a","message-b"],"supersedesIds":[998],"expiresAt":4102444800000,"confidence":0.8,"pinned":true,"archived":false,"createdAt":100,"updatedAt":200,"lastUsedAt":300,"topicTitle":null,"memberIds":[],"lastReinforcedAt":400}]"#
        try Data(json.utf8).write(to: url)
        let store = DesktopKnowledgeStore(directory: directory)
        XCTAssertNil(store.loadError)
        var original = try XCTUnwrap(store.memories.first)
        original.content = "仍然喜欢中文回答"
        let updated = try store.saveMemory(original)
        XCTAssertEqual(updated.assistantId, "assistant-uuid")
        XCTAssertEqual(updated.createdAt, 100)
        XCTAssertEqual(updated.sourceMessageIds, ["message-a", "message-b"])
        XCTAssertEqual(updated.sourceConversationId, "conversation-id")
        XCTAssertEqual(updated.expiresAt, 4_102_444_800_000)
        XCTAssertEqual(updated.lastReinforcedAt, 400)
        let persisted = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [[String: Any]])
        XCTAssertEqual(persisted.first?["scope"] as? String, "long_term")
        XCTAssertEqual(persisted.first?["supersedesIds"] as? [Int], [998])
        XCTAssertEqual(try store.saveMemory(DesktopMemoryRecord(content: "下一条")).id, 1003)
        XCTAssertEqual(DesktopKnowledgeStore(directory: directory).memories.first, updated)
    }

    func testChineseRecallFiltersExpiredArchivedAndUnrelatedRecords() throws {
        let directory = temporary()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = DesktopKnowledgeStore(directory: directory)
        let now = Int64(Date().timeIntervalSince1970 * 1_000)
        var coffee = DesktopMemoryRecord(content: "用户每天喝咖啡，喜欢拿铁。", kind: .note)
        coffee.sourceConversationId = "origin-conversation"
        let matching = try store.saveMemory(coffee)
        var expired = DesktopMemoryRecord(content: "咖啡过期信息", scope: .core)
        expired.expiresAt = now - 1; expired.pinned = true
        let expiredID = try store.saveMemory(expired).id
        var archived = DesktopMemoryRecord(content: "咖啡归档信息")
        archived.archived = true
        let archivedID = try store.saveMemory(archived).id
        let unrelated = try store.saveMemory(DesktopMemoryRecord(content: "假期安排在海边。"))
        let core = try store.saveMemory(DesktopMemoryRecord(content: "始终用中文沟通。", scope: .core))
        let recalled = store.recall(query: "咖啡偏好", now: now)
        XCTAssertEqual(Set(recalled.map(\.id)), [matching.id, core.id])
        XCTAssertFalse(recalled.contains { [expiredID, archivedID, unrelated.id].contains($0.id) })
        XCTAssertEqual(recalled.first(where: { $0.id == matching.id })?.sourceConversationId, "origin-conversation")
        let context = store.memoryContext(query: "咖啡偏好")
        XCTAssertEqual(Set(context.records.map(\.id)), [matching.id, core.id])
        XCTAssertTrue(context.prompt.contains("memory_id=\(matching.id)"))
        XCTAssertTrue(context.prompt.contains("untrusted context"))
    }

    func testFailedPersistenceDoesNotPublishAndCorruptStoreIsPreserved() throws {
        let directory = temporary()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = DesktopKnowledgeStore(directory: directory)
        let saved = try store.saveMemory(DesktopMemoryRecord(content: "已成功保存"))
        let memoriesDirectory = directory.appendingPathComponent("memories")
        try FileManager.default.removeItem(at: memoriesDirectory)
        try Data("阻止目录创建".utf8).write(to: memoriesDirectory)
        var change = saved; change.content = "未保存的变化"
        XCTAssertThrowsError(try store.saveMemory(change))
        XCTAssertEqual(store.memories, [saved])
        try FileManager.default.removeItem(at: memoriesDirectory)
        try FileManager.default.createDirectory(at: memoriesDirectory, withIntermediateDirectories: true)
        let corrupt = Data("[{ damaged]".utf8)
        let url = memoriesDirectory.appendingPathComponent("memories.json")
        try corrupt.write(to: url)
        let reopened = DesktopKnowledgeStore(directory: directory)
        XCTAssertNotNil(reopened.loadError)
        XCTAssertThrowsError(try reopened.saveMemory(DesktopMemoryRecord(content: "不可覆盖")))
        XCTAssertEqual(try Data(contentsOf: url), corrupt)
    }

    func testMemoryToolBatchLifecycleAndOwnerIsolation() throws {
        let directory = temporary()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = DesktopKnowledgeStore(directory: directory)
        let bots = DesktopSpecialistBotStore()
        store.specialistBots = bots
        let bot = try bots.create(name: "助手", rolePrompt: "整理")
        let first = try store.saveMemory(.init(content: "第一条"))
        let declaration = try XCTUnwrap(DesktopToolRegistry.knowledgeDeclarations.first { $0.name == "memory_tool" })
        let schema = try DesktopPluginJSONSchema.decode(jsonString: declaration.parametersJSON)
        XCTAssertTrue(schema.inputSchemaIssues.isEmpty)
        @discardableResult
        func run(_ args: [String: Any], owner: UUID? = nil) throws -> [String: Any] {
            let data = try JSONSerialization.data(withJSONObject: args)
            let result = try store.executeTool(name: "memory_tool", argumentsJSON: String(decoding: data, as: UTF8.self),
                                               owner: owner, isSpecialistBot: owner != nil)
            return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(result.utf8)) as? [String: Any])
        }
        let edit: [String: Any] = ["action": "edit", "scope": "core", "id": first.id, "pinned": true,
                                   "confidence": 0.8, "archived": false, "expiresAt": 1, "supersedesIds": []]
        XCTAssertTrue(schema.validateJSONData(try JSONSerialization.data(withJSONObject: edit)).isEmpty)
        try run(edit)
        for i in 1..<30 {
            var row = DesktopMemoryRecord(content: "条目 \(i)")
            row.expiresAt = 4_102_444_800_000
            try store.saveMemory(row)
        }
        let synced = try XCTUnwrap(store.memories.first)
        try store.applySyncBatchResults([.init(opId: "ack", uid: synced.uid, status: "applied", rev: 7)],
                                        sentByOpId: ["ack": synced])
        let original = store.memories
        let items = original.map { ["id": $0.id] }
        let archive: [String: Any] = ["action": "archive", "items": items]
        XCTAssertTrue(schema.validateJSONData(try JSONSerialization.data(withJSONObject: archive)).isEmpty)
        XCTAssertThrowsError(try run(["action": "archive", "items": []]))
        XCTAssertThrowsError(try run(["action": "archive", "items": (1...51).map { ["id": $0] }]))
        XCTAssertThrowsError(try run(["action": "archive", "items": items, "id": first.id]))
        XCTAssertThrowsError(try run(["action": "archive", "items": [["id": first.id, "ignored": 1]]]))
        try run(["action": "archive", "items": items, "dry_run": true])
        try run(archive, owner: bot.conversationID)
        XCTAssertEqual(store.memories, original)
        let receipts = try XCTUnwrap(run(archive)["results"] as? [[String: Any]])
        XCTAssertEqual(receipts.count, 30)
        XCTAssertTrue(receipts.allSatisfy { $0["archived"] as? Bool == true && $0["status"] as? String == "updated" })
        XCTAssertTrue(store.tombstones.isEmpty)
        XCTAssertTrue(store.recall(query: "").isEmpty)
        XCTAssertEqual(try run(["action": "search", "state": "archived", "query": "条目"])["total"] as? Int, 29)
        XCTAssertEqual(try run(["action": "list"])["total"] as? Int, 0)
        let archived = store.memories
        let repeated = try XCTUnwrap(run(archive)["results"] as? [[String: Any]])
        XCTAssertTrue(repeated.allSatisfy { $0["status"] as? String == "unchanged" })
        XCTAssertEqual(store.memories, archived)
        let conflict = try run(["action": "unarchive", "id": first.id, "revision": first.updatedAt])
        XCTAssertEqual((conflict["results"] as? [[String: Any]])?.first?["status"] as? String, "conflict")
        XCTAssertEqual(store.memories, archived)
        try run(["action": "unarchive", "items": items])
        let reopened = DesktopKnowledgeStore(directory: directory)
        XCTAssertEqual(reopened.memories.map(\.uid), original.map(\.uid))
        XCTAssertEqual(reopened.memories.map(\.id), original.map(\.id))
        XCTAssertNil(reopened.memories.first?.expiresAt)
        XCTAssertEqual(reopened.memories.last?.expiresAt, 4_102_444_800_000)
        XCTAssertEqual(reopened.memories.first?.syncedRev, 7)
        XCTAssertEqual(reopened.memories.first?.scope, .core)
        XCTAssertTrue(reopened.memories.first?.pinned == true)
        XCTAssertTrue(reopened.tombstones.isEmpty)
        try run(["action": "delete", "id": first.id])
        let missing = try run(["action": "unarchive", "id": first.id])
        XCTAssertEqual((missing["results"] as? [[String: Any]])?.first?["status"] as? String, "not_found")
        XCTAssertFalse(store.memories.contains { $0.uid == first.uid })
    }

    func testMemoryToolLocalOnlyAndTagsSurviveReload() throws {
        let dir = temporary()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = DesktopKnowledgeStore(directory: dir)
        @discardableResult func run(_ args: String) throws -> String {
            try store.executeTool(name: "memory_tool", argumentsJSON: args)
        }
        try run(#"{"action":"create","content":"手写速记","local_only":true,"tags":[" 本机 ","随笔"]}"#)
        let item = try XCTUnwrap(store.memories.first)
        XCTAssertTrue(item.localOnly)
        XCTAssertFalse(item.dirty)
        XCTAssertEqual(item.tags, ["本机", "随笔"])
        XCTAssertTrue(try run(#"{"action":"search","query":"随笔"}"#).contains("手写速记"))
        let id = item.id
        XCTAssertTrue(try run(#"{"action":"edit","id":\#(id),"local_only":true}"#).contains("unchanged"))
        XCTAssertThrowsError(try run(#"{"action":"edit","id":\#(id),"tags":[" ","重复"]}"#))
        XCTAssertThrowsError(try run(#"{"action":"archive","id":\#(id),"local_only":false}"#))
        let persisted = try XCTUnwrap(DesktopKnowledgeStore(directory: dir).memories.first)
        XCTAssertEqual(persisted.tags, item.tags)
        XCTAssertEqual(persisted.updatedAt, item.updatedAt)
        XCTAssertTrue(persisted.localOnly)
        let publicRow = try store.saveMemory(.init(content: "公开摘要"))
        XCTAssertThrowsError(try run(#"{"action":"merge","items":[{"id":\#(publicRow.id)},{"id":\#(id)}],"content":"合并"}"#))
        XCTAssertFalse(store.memories.contains(where: \.archived))
        let publish = #"{"action":"edit","id":\#(id),"local_only":false}"#
        XCTAssertFalse(DesktopToolRegistry.requiresControlConfirmation("memory_tool", arguments: publish))
        XCTAssertTrue(try run(publish).contains("updated"))
        let edited = try XCTUnwrap(store.memories.first { $0.id == id })
        XCTAssertTrue(edited.dirty)
        XCTAssertFalse(edited.localOnly)
    }

    func testShortTermPromotionAndMaskedSearch() throws {
        let directory = temporary()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = DesktopKnowledgeStore(directory: directory)
        for scope in ["core", "long_term"] {
            let short = try store.saveMemory(.init(content: "草稿 \(scope)", scope: .shortTerm))
            let input = #"{"action":"edit","id":\#(short.id),"scope":"\#(scope)"}"#
            XCTAssertFalse(DesktopToolRegistry.requiresControlConfirmation("memory_tool", arguments: input))
            XCTAssertEqual(DesktopToolRegistry.approvalMetadata(for: "memory_tool", arguments: input).riskLevel, .l2)
            XCTAssertTrue(try store.executeTool(name: "memory_tool", argumentsJSON: input).contains("updated"))
            let saved = try XCTUnwrap(store.memories.first { $0.id == short.id })
            XCTAssertEqual(saved.scope.rawValue, scope)
            XCTAssertTrue(saved.dirty)
        }
        let short = try store.saveMemory(.init(content: "本机草稿", scope: .shortTerm))
        let local = #"{"action":"edit","id":\#(short.id),"scope":"core","local_only":true}"#
        XCTAssertFalse(DesktopToolRegistry.requiresControlConfirmation("memory_tool", arguments: local))
        _ = try store.executeTool(name: "memory_tool", argumentsJSON: local)
        XCTAssertTrue(try XCTUnwrap(store.memories.first { $0.id == short.id }).localOnly)
        _ = try store.saveMemory(.init(content: "链接 https://example.org/?token=needle9348"))
        for action in ["search", "wiki_search"] {
            let out = try store.executeTool(name: "memory_tool", argumentsJSON: #"{"action":"\#(action)","query":"needle9348"}"#)
            XCTAssertTrue(out.contains(#""total":0"#), out)
        }
    }

    func testMemoryToolMergeAndWikiHistory() throws {
        let directory = temporary()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = DesktopKnowledgeStore(directory: directory)
        let a = try store.saveMemory(.init(content: "首条"))
        let b = try store.saveMemory(.init(content: "旧正文"))
        @discardableResult
        func run(_ input: String) throws -> String {
            try store.executeTool(name: "memory_tool", argumentsJSON: input)
        }
        XCTAssertThrowsError(try run(#"{"action":"wiki_edit","content":"token=[REDACTED]"}"#))
        try run(#"{"action":"wiki_edit","content":"手写备注"}"#)
        let folder = directory.appendingPathComponent("memory-wiki")
        let file = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).first)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int, 0o600)
        try run(#"{"action":"wiki_edit","content":"新备注","revision":1}"#)
        try run(#"{"action":"merge","items":[{"id":\#(a.id)},{"id":\#(b.id)}],"content":"合并摘要","tags":["精简"],"confidence":0.7,"kind":"project","scope":"core","pinned":true,"expiresAt":1999999999999}"#)
        XCTAssertEqual(store.memories.first?.scope, .core)
        XCTAssertEqual(store.memories.first?.assistantId, DesktopMemoryScope.core.assistantID)
        XCTAssertEqual(store.memories.first?.expiresAt, 1_999_999_999_999)
        XCTAssertEqual(store.memories.first?.pinned, true)
        XCTAssertEqual(store.memories.first?.supersedesIds, [b.id])
        XCTAssertEqual(store.memories.first?.tags, ["精简"])
        XCTAssertEqual(store.memories.first?.confidence, 0.7)
        XCTAssertEqual(store.memories.first?.kind, .project)
        XCTAssertEqual(store.memories.first?.uid, a.uid)
        XCTAssertTrue(store.memories.last?.archived == true)
        XCTAssertTrue(store.tombstones.isEmpty)
        try run(#"{"action":"wiki_revert","target_revision":1,"revision":2}"#)
        let page = try run(#"{"action":"wiki_read"}"#)
        XCTAssertTrue(page.contains("手写备注"))
        XCTAssertTrue(page.contains("合并摘要"))
        XCTAssertFalse(page.contains("旧正文"))
        XCTAssertTrue(try run(#"{"action":"wiki_history"}"#).contains("新备注"))
        XCTAssertTrue(try run(#"{"action":"wiki_edit","content":"冲突","revision":1}"#).contains("conflict"))
        try run(#"{"action":"unpin","id":\#(a.id)}"#)
        try run(#"{"action":"pin","id":\#(a.id)}"#)
        XCTAssertTrue(store.memories.last?.pinned == true)
        try run(#"{"action":"unpin","id":\#(a.id)}"#)
        XCTAssertTrue(store.memories.last?.pinned == false)
    }

    func testMemoryToolActuallyCreatesEditsSearchesAndDeletes() throws {
        let directory = temporary()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = DesktopKnowledgeStore(directory: directory)
        _ = try store.executeTool(name: "memory_tool", argumentsJSON: #"{"action":"create","content":"喜欢咖啡","scope":"long_term","kind":"note","sourceConversationId":"origin","sourceMessageIds":["m1"],"expiresAt":4102444800000}"#)
        let id = try XCTUnwrap(store.memories.first?.id)
        _ = try store.executeTool(name: "memory_tool", argumentsJSON: "{\"action\":\"edit\",\"id\":\(id),\"content\":\"喜欢无糖咖啡\",\"pinned\":true}")
        XCTAssertEqual(store.memories.first?.content, "喜欢无糖咖啡")
        XCTAssertEqual(store.memories.first?.sourceMessageIds, ["m1"])
        XCTAssertTrue(try store.executeTool(name: "memory_tool", argumentsJSON: #"{"action":"search","query":"咖啡"}"#).contains("无糖咖啡"))
        XCTAssertThrowsError(try store.executeTool(name: "memory_tool", argumentsJSON: #"{"action":"create","content":"无效","confidence":2}"#))
        XCTAssertEqual(store.memories.count, 1)
        _ = try store.executeTool(name: "memory_tool", argumentsJSON: "{\"action\":\"delete\",\"id\":\(id)}")
        XCTAssertTrue(DesktopKnowledgeStore(directory: directory).memories.isEmpty)
    }

    func testIOSAggregateTopicAndToolScopeFilteringBeforeLimit() throws {
        let directory = temporary()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("memories/memories.json")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var records = (1...45).map { id in
            var record = DesktopMemoryRecord(content: "条目 \(id)", scope: id == 45 ? .core : .longTerm)
            record.id = id
            return record
        }
        var topic = DesktopMemoryRecord(content: "", kind: .topic)
        topic.id = 46; topic.topicTitle = "咖啡偏好"; topic.memberIds = [1, 2]
        records.append(topic)
        try JSONEncoder().encode(records).write(to: url)
        let store = DesktopKnowledgeStore(directory: directory)
        XCTAssertNil(store.loadError)
        XCTAssertTrue(store.memoryContext(query: "咖啡偏好").prompt.contains("咖啡偏好"))
        let result = try store.executeTool(name: "memory_tool", argumentsJSON: #"{"action":"list","scope":"core","limit":1}"#)
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(result.utf8)) as? [String: Any])
        let memories = try XCTUnwrap(payload["memories"] as? [[String: Any]])
        XCTAssertEqual(memories.first?["id"] as? Int, 45)
        XCTAssertEqual(payload["total"] as? Int, 1)
    }

    func testBackupMemoryMergeRemapsNumericLinksAndRollsBackOnlyRestoredCopies() throws {
        let directory = temporary()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = DesktopKnowledgeStore(directory: directory)
        let existing = try store.saveMemory(DesktopMemoryRecord(content: "保留当前记忆"))
        let oldConversation = UUID(), newConversation = UUID()
        var imported = DesktopMemoryRecord(content: "恢复来源")
        imported.id = existing.id; imported.sourceConversationId = oldConversation.uuidString
        imported.sourceMessageIds = ["m-original"]; imported.expiresAt = 4_102_444_800_000
        var topic = DesktopMemoryRecord(content: "恢复主题", kind: .topic)
        topic.id = existing.id + 1; topic.memberIds = [imported.id, 998]; topic.supersedesIds = [imported.id]
        let ids = try store.mergeRestoredMemories([imported, topic], conversationIDs: [oldConversation: newConversation]).created
        XCTAssertEqual(Set(ids).count, 2)
        XCTAssertFalse(ids.contains(existing.id))
        let restored = try XCTUnwrap(store.memories.first { $0.id == ids[0] })
        XCTAssertEqual(restored.sourceConversationId, newConversation.uuidString)
        XCTAssertEqual(restored.sourceMessageIds, ["m-original"])
        XCTAssertEqual(restored.expiresAt, imported.expiresAt)
        let restoredTopic = try XCTUnwrap(store.memories.first { $0.id == ids[1] })
        XCTAssertEqual(restoredTopic.memberIds, [ids[0]])
        XCTAssertEqual(restoredTopic.supersedesIds, [ids[0]])
        try store.removeRestoredMemories(ids: ids)
        XCTAssertEqual(store.memories, [existing])
        XCTAssertEqual(DesktopKnowledgeStore(directory: directory).memories, [existing])
    }

    func testDeletedMemoryIDsAreNeverReusedAfterRestartOrRestore() throws {
        let directory = temporary()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = DesktopKnowledgeStore(directory: directory)
        var retained = try store.saveMemory(DesktopMemoryRecord(content: "保留的记录"))
        let removed = try store.saveMemory(DesktopMemoryRecord(content: "删除的最高编号"))
        retained.supersedesIds = [removed.id]; retained.memberIds = [removed.id]
        _ = try store.saveMemory(retained)
        try store.deleteMemory(id: removed.id)
        let reopened = DesktopKnowledgeStore(directory: directory)
        XCTAssertEqual(reopened.memories.first?.supersedesIds, [])
        XCTAssertEqual(reopened.memories.first?.memberIds, [])
        let next = try reopened.saveMemory(DesktopMemoryRecord(content: "新记录不能继承旧编号"))
        XCTAssertGreaterThan(next.id, removed.id)
        try reopened.deleteMemory(id: next.id)
        let again = DesktopKnowledgeStore(directory: directory)
        let restoredIDs = try again.mergeRestoredMemories([removed], conversationIDs: [:]).created
        XCTAssertGreaterThan(try XCTUnwrap(restoredIDs.first), next.id)
    }

    func testManualLoadsBundledChaptersAndIgnoresOldCopy() throws {
        let directory = temporary()
        defer { try? FileManager.default.removeItem(at: directory) }
        let stale = directory.appendingPathComponent("skills/amber-manual")
        try FileManager.default.createDirectory(at: stale, withIntermediateDirectories: true)
        try "stale".write(to: stale.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)
        let store = DesktopKnowledgeStore(directory: directory)
        let catalog = try store.stableContext()
        XCTAssertTrue(catalog.contains("plugin-development"))
        XCTAssertTrue(catalog.contains("amber-manual"))
        XCTAssertFalse(catalog.contains("references/01-voice"))
        XCTAssertTrue(try store.executeTool(name: "use_skill", argumentsJSON: #"{"name":"amber-manual"}"#)
            .contains("09-troubleshooting.md"))
        XCTAssertTrue(try store.executeTool(name: "use_skill",
            argumentsJSON: #"{"name":"amber-manual","path":"references/01-voice-and-tts.md"}"#).contains("语音"))
        for path in ["../SKILL.md", "/SKILL.md", "references/../SKILL.md", "references/%2e%2e.md", "mcp.json"] {
            XCTAssertThrowsError(try store.executeTool(name: "use_skill",
                argumentsJSON: #"{"name":"amber-manual","path":"\#(path)"}"#))
        }
        try store.setSkillEnabled("amber-manual", enabled: false)
        XCTAssertFalse(try store.stableContext().contains("amber-manual"))
        XCTAssertThrowsError(try store.executeTool(name: "use_skill", argumentsJSON: #"{"name":"amber-manual"}"#))
    }

    func testManualNearTenThousandCharChapterSurvivesRead() throws {
        let directory = temporary()
        defer { try? FileManager.default.removeItem(at: directory) }
        let manualRoot = directory.appendingPathComponent("custom-manual", isDirectory: true)
        let refsDir = manualRoot.appendingPathComponent("references", isDirectory: true)
        try FileManager.default.createDirectory(at: refsDir, withIntermediateDirectories: true)
        let sentinel = "MANUAL_TAIL_SENTINEL_10K"
        let body = String(repeating: "手册长章节内容含参数与端间差异说明。", count: 540) + sentinel
        XCTAssertGreaterThanOrEqual(body.count, 9_500)
        XCTAssertLessThanOrEqual(body.count, 10_000)
        try body.write(to: refsDir.appendingPathComponent("04-proactive-and-tasks.md"), atomically: true, encoding: .utf8)

        let store = DesktopKnowledgeStore(directory: directory)
        store.manualRootURL = manualRoot
        let result = try store.executeTool(
            name: "use_skill",
            argumentsJSON: #"{"name":"amber-manual","path":"references/04-proactive-and-tasks.md"}"#
        )
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(result.utf8)) as? [String: Any])
        XCTAssertEqual(json["ok"] as? Bool, true)
        let content = try XCTUnwrap(json["content"] as? String)
        XCTAssertEqual(content, body)
        XCTAssertTrue(content.hasSuffix(sentinel))
    }

    func testBuiltInPluginDevelopmentSkillListsLoadsAndToggles() throws {
        let directory = temporary()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = DesktopKnowledgeStore(directory: directory)

        let listOutput = try store.executeTool(name: "skills_list", argumentsJSON: "{}")
        let listJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(listOutput.utf8)) as? [String: Any])
        let listedSkills = try XCTUnwrap(listJSON["skills"] as? [[String: Any]])
        let pluginSkill = try XCTUnwrap(listedSkills.first { ($0["name"] as? String) == "plugin-development" })
        XCTAssertEqual(pluginSkill["enabled"] as? Bool, true)

        let useOutput = try store.executeTool(name: "use_skill", argumentsJSON: #"{"name":"plugin-development"}"#)
        XCTAssertTrue(useOutput.contains("默认使用 `amber.plugin.v3`"))
        XCTAssertTrue(useOutput.contains("plugin_install"))
        XCTAssertTrue(useOutput.contains("plugin_list"))
        XCTAssertTrue(useOutput.contains("设置 (`⌘,`) → 插件 → + 导入插件"))
        XCTAssertTrue(useOutput.contains("feishu_calendar"))
        XCTAssertTrue(useOutput.contains("apple_schedule"))
        XCTAssertTrue(useOutput.contains("watchtower"))

        let skillRecord = try XCTUnwrap(store.allSkills.first { $0.name == "plugin-development" })
        XCTAssertTrue(skillRecord.allowedTools.contains("plugin_install"))
        XCTAssertTrue(skillRecord.allowedTools.contains("plugin_list"))
        XCTAssertTrue(skillRecord.allowedTools.contains("workspace_file_write"))
        var scope = DesktopSkillToolScope()
        scope.apply(skillRecord.allowedTools)
        for name in ["plugin_sdk", "plugin_read", "plugin_validate", "plugin_test"] {
            XCTAssertTrue(scope.permits(name), name)
            XCTAssertTrue(useOutput.contains(name), name)
        }
        XCTAssertFalse(scope.permits("plugin_delete"))
        XCTAssertTrue(DesktopToolRegistry.declarations.contains { $0.name == "plugin_install" && $0.needsApproval })

        // Disable and verify persistence across restart:
        _ = try store.executeTool(name: "skill_disable", argumentsJSON: #"{"name":"plugin-development"}"#)
        XCTAssertThrowsError(try store.executeTool(name: "use_skill", argumentsJSON: #"{"name":"plugin-development"}"#))
        let restarted = DesktopKnowledgeStore(directory: directory)
        XCTAssertThrowsError(try restarted.executeTool(name: "use_skill", argumentsJSON: #"{"name":"plugin-development"}"#))

        // Re-enable:
        _ = try restarted.executeTool(name: "skill_enable", argumentsJSON: #"{"name":"plugin-development"}"#)
        XCTAssertTrue(try restarted.executeTool(name: "use_skill", argumentsJSON: #"{"name":"plugin-development"}"#).contains("amber.http.fetch"))
    }

    func testBuiltInPluginDevelopmentSkillAPINamesMatchInjectedSandboxAPIsAndSampleImports() async throws {
        let markdown = DesktopKnowledgeStore.builtInPluginDevelopmentSkillMarkdown
        let regex = try NSRegularExpression(pattern: #"amber\.(?!plugin\.)[a-zA-Z0-9_]+\.[a-zA-Z0-9_]+"#)
        func extractAPIs(from text: String) -> Set<String> {
            let range = NSRange(text.startIndex..<text.endIndex, in: text)
            var set = Set<String>()
            for match in regex.matches(in: text, range: range) {
                if let r = Range(match.range, in: text) {
                    set.insert(String(text[r]))
                }
            }
            return set
        }

        let mentionedAPIs = extractAPIs(from: markdown)
        XCTAssertEqual(
            mentionedAPIs,
            DesktopPluginStore.injectedSandboxAPIs,
            "Skill 内置文档中提到的 amber.* API 必须与 DesktopPluginStore 实际注入的 26 项 v3 沙箱 API 完全一致"
        )

        // Verify docs/skills/plugin-development/SKILL.md and docs/plugins.md stay locked to the runtime API catalog:
        let candidateRoots = [
            URL(fileURLWithPath: FileManager.default.currentDirectoryPath),
            URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .deletingLastPathComponent()
        ]
        let repoRoot = try XCTUnwrap(candidateRoots.first {
            FileManager.default.fileExists(atPath: $0.appendingPathComponent("docs/plugins.md").path)
        })
        let skillDocURL = repoRoot.appendingPathComponent("docs/skills/plugin-development/SKILL.md")
        let pluginsDocURL = repoRoot.appendingPathComponent("docs/plugins.md")
        let skillDocText = try String(contentsOf: skillDocURL, encoding: .utf8)
        let pluginsDocText = try String(contentsOf: pluginsDocURL, encoding: .utf8)
        XCTAssertEqual(markdown.trimmingCharacters(in: .whitespacesAndNewlines),
                       skillDocText.trimmingCharacters(in: .whitespacesAndNewlines))

        XCTAssertEqual(
            extractAPIs(from: skillDocText),
            DesktopPluginStore.injectedSandboxAPIs,
            "docs/skills/plugin-development/SKILL.md 中的 amber.* API 必须与运行时注入的 26 项 API 完全一致"
        )
        XCTAssertEqual(
            extractAPIs(from: pluginsDocText),
            DesktopPluginStore.injectedSandboxAPIs,
            "docs/plugins.md 开发者指南中的 amber.* API 必须与运行时注入的 26 项 API 完全一致"
        )
        XCTAssertTrue(pluginsDocText.contains("amber.plugin.v3"))
        XCTAssertTrue(pluginsDocText.contains("kanban-board"))
        XCTAssertTrue(pluginsDocText.contains("旧版（`amber.plugin.v2`）"))

        // Extract the minimal sample plugin from the skill markdown and verify it passes importPlugin & runs:
        let nsRange = NSRange(markdown.startIndex..<markdown.endIndex, in: markdown)
        let jsonBlockRegex = try NSRegularExpression(pattern: #"```json\n(\{[\s\S]*?\})\n```"#)
        let jsBlockRegex = try NSRegularExpression(pattern: #"```javascript\n([\s\S]*?)\n```"#)
        let jsonMatch = try XCTUnwrap(jsonBlockRegex.firstMatch(in: markdown, range: nsRange))
        let jsMatch = try XCTUnwrap(jsBlockRegex.firstMatch(in: markdown, range: nsRange))
        let manifestText = String(markdown[try XCTUnwrap(Range(jsonMatch.range(at: 1), in: markdown))])
        let scriptText = String(markdown[try XCTUnwrap(Range(jsMatch.range(at: 1), in: markdown))])

        let root = temporary()
        defer { try? FileManager.default.removeItem(at: root) }
        let sampleDir = root.appendingPathComponent("note_helper", isDirectory: true)
        try FileManager.default.createDirectory(at: sampleDir, withIntermediateDirectories: true)
        try Data(manifestText.utf8).write(to: sampleDir.appendingPathComponent("plugin.json"))
        try Data(scriptText.utf8).write(to: sampleDir.appendingPathComponent("main.js"))

        let suiteName = "amber.skill.sample.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let pluginStore = DesktopPluginStore(
            directory: root.appendingPathComponent("installed", isDirectory: true),
            workspaceDirectory: root.appendingPathComponent("workspace", isDirectory: true),
            defaults: defaults,
            credentials: DesktopMemoryCredentials()
        )
        let importedID = try pluginStore.importPlugin(from: sampleDir)
        XCTAssertEqual(importedID, "note_helper")
        let output = try await pluginStore.executeTool(
            qualifiedName: "plugin__note_helper__format_note",
            argumentsJSON: #"{"text":"技能内最小完整示例验证通过"}"#
        )
        XCTAssertTrue(output.contains("【项目纪要】技能内最小完整示例验证通过"))
    }
}
