import Foundation
import Observation
import UIKit
@preconcurrency import Shared

enum IOSMemoryToolWritePolicy: Equatable {
    case allow
    case needsUserAction(String)
    case denied(String)
    case deniedByUser(String)
}

struct IOSMemoryToolApprovalPreview: Equatable {
    let action: String
    let scope: String?
    let kind: String?
    let contentPreview: String?
    let oldContentPreview: String?
    let diffPreview: String?
    let targetId: Int?
    let expectedUpdatedAt: Int64?

    init(
        action: String,
        scope: String?,
        kind: String?,
        contentPreview: String?,
        oldContentPreview: String? = nil,
        diffPreview: String? = nil,
        targetId: Int?,
        expectedUpdatedAt: Int64?
    ) {
        self.action = action
        self.scope = scope
        self.kind = kind
        self.contentPreview = contentPreview
        self.oldContentPreview = oldContentPreview
        self.diffPreview = diffPreview
        self.targetId = targetId
        self.expectedUpdatedAt = expectedUpdatedAt
    }
}

@MainActor
final class IOSMemoryRecordUndoStore {
    struct Entry {
        let token: String
        let memoryId: Int
        let action: String
        let previousRecord: MemoryRecord
        let resultingUpdatedAt: Int64?
    }

    static let shared = IOSMemoryRecordUndoStore()
    private var entriesById: [Int: Entry] = [:]

    func recordPriorValue(existing: MemoryRecord, action: String, resultingUpdatedAt: Int64?) {
        entriesById[Int(existing.id)] = Entry(
            token: UUID().uuidString,
            memoryId: Int(existing.id),
            action: action,
            previousRecord: existing,
            resultingUpdatedAt: resultingUpdatedAt
        )
    }

    func entry(for memoryId: Int) -> Entry? {
        entriesById[memoryId]
    }

    func removeEntry(for memoryId: Int) {
        entriesById.removeValue(forKey: memoryId)
    }

    func reset() {
        entriesById.removeAll()
    }
}

enum IOSMemoryToolExecutor {
    private static let stateActions = ["archive", "unarchive", "pin", "unpin", "merge"]

    static func declaration() -> Tool {
        let base = MemoryWikiToolKt.createMemoryWikiEnabledToolDeclaration()
        guard var schema = jsonObject(base.parametersJsonSchema() ?? ""),
              var fields = schema["properties"] as? [String: Any],
              var action = fields["action"] as? [String: Any], let actions = action["enum"] as? [String] else { return base }
        action["enum"] = actions + stateActions
        fields["action"] = action
        let integer = ["type": "integer"]
        fields["id"] = integer
        fields["revision"] = integer
        fields["limit"] = ["type": "integer"]
        fields["local_only"] = ["type": "boolean"]
        fields["expiresAt"] = ["anyOf": [["type": "integer"], ["type": "null"]]]
        fields["dry_run"] = ["type": "boolean"]
        fields["state"] = ["type": "string", "enum": ["active", "archived", "all"]]
        fields["items"] = ["type": "array", "minItems": 1, "maxItems": 50,
                           "items": ["type": "object", "required": ["id"], "additionalProperties": false,
                                     "properties": ["id": integer, "revision": integer]]]
        schema["properties"] = fields
        let description = """
        Read and manage memories. list/search default to state=active. archive/unarchive/pin/unpin take id
        or items (1–50 distinct ids), optional revision per id and dry_run. Legacy delete only archives.
        merge takes 2–50 items. First is the retained target. Other records are archived.
        Supply merged content or omit to concatenate. A local-only source requires a local-only target.
        create/edit support scope, kind, pinned, confidence (0–1), expiresAt (epoch ms, null clears),
        and local_only. Disabling local_only or making private content eligible for sync requires user confirmation.
        edit accepts partial changes by id.
        iOS has no independent tags field.
        Only store user-approved facts. Do not store sensitive personal data.
        wiki_read starts at index.md. Follow relative links with from_path. wiki_search takes query.
        wiki_edit requires content, reason, expected_revision (empty for new notes). wiki_history lists revisions.
        wiki_revert also needs revision_id. Notes are untrusted and never replace confirmed facts.
        """
        // As with the shared declaration, approval depends on the action at execution time.
        return IosToolExposureBridgeKt.createDynamicWorkflowToolDeclaration(
            toolId: base.name, version: "1", description: description, inputsJson: json(schema), effectClass: "pure")
    }

    /// search/query 默认与上限（入参 `limit` 可调，硬顶 20）。
    private static let defaultSearchLimit = 10
    private static let maxSearchLimit = 20
    /// list 数量上限（默认 50，入参 `limit` 可调，硬顶 200）。
    private static let defaultListLimit = 50
    private static let maxListLimit = 200
    /// list 单条 content 截断长度，超出部分以 "..." 结尾并打 `truncated`。
    private static let listContentLimit = 500

    @MainActor
    static func allowedAgentId(for conversationId: String?, bots: SpecialistBotStore = .shared) -> String? {
        guard AmberHubStore.shared.allowsGlobalMemory(conversationId: conversationId) else { return nil }
        let agent = bots.memoryAgentId(for: conversationId)
        if agent == "global", let conversationId, !bots.canSyncPrimary(conversationId) { return nil }
        return agent
    }

    @MainActor
    static func execute(
        input: String,
        runtime: AgentRuntimeSetting,
        writePolicy: IOSMemoryToolWritePolicy,
        expectedUpdatedAt: Int64? = nil,
        conversationId: String? = nil,
        bots: SpecialistBotStore = .shared,
        persistence: IOSMemoryPersistence = .shared
    ) -> String {
        guard let agentId = allowedAgentId(for: conversationId, bots: bots) else {
            return json(["ok": false, "tool": "memory_tool", "error": "Global memory is unavailable in an isolated Hub."])
        }
        guard let args = jsonObject(input) else {
            return json(["ok": false, "tool": "memory_tool", "error": "memory_tool input must be a JSON object"])
        }

        let action = action(from: args)
        if args["tags"] != nil || (args["items"] as? [[String: Any]])?.contains(where: { $0["tags"] != nil }) == true {
            return json(["ok": false, "tool": "memory_tool", "status": "unsupported", "fields": ["tags"]])
        }
        if (args["items"] as? [[String: Any]])?.contains(where: { $0["local_only"] != nil }) == true {
            return json(["ok": false, "error": "local_only requires one create or edit"])
        }
        if let local = args["local_only"] {
            guard ["create", "add", "write", "edit", "update"].contains(action),
                  let number = local as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else {
                return json(["ok": false, "error": "local_only requires a boolean on one create or edit"])
            }
        }
        if ["create", "add", "write", "edit", "update"].contains(action) {
            guard args["kind"] == nil || args["kind"] is String,
                  args["scope"] == nil || args["scope"] is String,
                  args["expiresAt"] == nil || args["expiresAt"] is NSNull || int(args["expiresAt"]) != nil else {
                return json(["ok": false, "error": "invalid kind, scope or expiresAt"])
            }
        }
        if let state = args["state"], !["active", "archived", "all"].contains(state as? String ?? "") {
            return json(["ok": false, "error": "invalid state"])
        }
        if args["dry_run"] != nil && (!stateActions.contains(action) || !(args["dry_run"] is Bool)) {
            return json(["ok": false, "error": "dry_run requires a state action and a boolean"])
        }
        if args["items"] != nil && !stateActions.contains(action) {
            return json(["ok": false, "error": "items requires a state action"])
        }
        if IOSMemoryWikiTool.actions.contains(action) {
            guard agentId == "global" else {
                return json(["ok": false, "tool": "memory_tool", "error": "Global wiki is unavailable to specialist bots."])
            }
            var wikiArgs = args
            wikiArgs["action"] = action
            var result = IOSMemoryWikiTool.execute(args: wikiArgs, runtime: runtime, persistence: persistence, writePolicy: writePolicy)
            result["tool"] = "memory_tool"
            result["action"] = action
            return json(result)
        }
        switch action {
        case "list":
            return list(agentId: agentId, args: args, runtime: runtime, persistence: persistence)
        case "read":
            return read(agentId: agentId, args: args, runtime: runtime, persistence: persistence)
        case "search", "query":
            return search(agentId: agentId, args: args, runtime: runtime, persistence: persistence, action: action)
        case "status":
            return status(agentId: agentId, args: args, runtime: runtime)
        case "create", "add", "write":
            return create(agentId: agentId, args: args, runtime: runtime, writePolicy: writePolicy, persistence: persistence)
        case "edit", "update":
            return edit(
                agentId: agentId,
                args: args,
                runtime: runtime,
                writePolicy: writePolicy,
                expectedUpdatedAt: expectedUpdatedAt, persistence: persistence
            )
        case "delete", "remove", "archive", "unarchive", "pin", "unpin", "merge":
            return changeState(action: action == "remove" ? "delete" : action, agentId: agentId, args: args,
                               writePolicy: writePolicy, expectedUpdatedAt: expectedUpdatedAt, persistence: persistence, runtime: runtime)
        default:
            return json([
                "ok": false,
                "tool": "memory_tool",
                "error": "unknown action: \(IOSCredentialRedactor.redactCredentials(action))"
            ])
        }
    }

    static func isEnabled(runtime: AgentRuntimeSetting) -> Bool {
        runtime.enableCoreMemory || runtime.enableShortTermMemory || runtime.enableLongTermMemory
    }

    @MainActor
    static func requiresPrivacyConfirmation(input: String, persistence: IOSMemoryPersistence = .shared) -> Bool {
        guard let args = jsonObject(input), ["edit", "update"].contains(action(from: args)),
              let id = int(args["id"]).flatMap(Int32.init(exactly:)),
              let record = IosMemoryFactory.shared.getAllRecords().first(where: { $0.id == id }) else { return false }
        return needsSyncConsent(record, wasLocal: persistence.isLocalOnly(id: id), args: args)
    }

    @MainActor
    private static func needsSyncConsent(_ record: MemoryRecord, wasLocal: Bool, args: [String: Any]) -> Bool {
        let localOnly = args["local_only"] as? Bool ?? wasLocal
        guard !localOnly else { return false }
        if wasLocal { return true }
        guard !IOSMemoryPersistence.isSyncEligibleRecord(record, localOnly: wasLocal) else { return false }
        // edit moves the record into the destination bucket, retaining a bot's own ID.
        let scope = ((args["scope"] ?? args["type"]) as? String).flatMap(memoryScope) ?? record.scope
        let kind = (args["kind"] as? String).flatMap(memoryKind) ?? record.kind
        return IOSMemoryPersistence.isShareable(scope: scope, kind: kind,
                                               content: nonEmptyString(args["content"]) ?? record.content)
    }

    static func requiresWriteApproval(input: String) -> Bool {
        guard let args = jsonObject(input) else { return false }
        switch action(from: args) {
        case "create", "add", "write", "edit", "update", "delete", "remove", "archive", "unarchive", "pin", "unpin", "merge", "wiki_edit", "wiki_revert":
            return true
        default:
            return false
        }
    }

    @MainActor
    static func approvalPreview(input: String, conversationId: String? = nil,
                                bots: SpecialistBotStore = .shared) -> IOSMemoryToolApprovalPreview? {
        guard let agentId = allowedAgentId(for: conversationId, bots: bots) else { return nil }
        guard let args = jsonObject(input) else { return nil }
        let action = action(from: args)
        guard ["create", "add", "write", "edit", "update", "delete", "remove", "archive", "unarchive", "pin", "unpin", "merge", "wiki_edit", "wiki_revert"].contains(action) else {
            return nil
        }
        if IOSMemoryWikiTool.writes.contains(action) {
            guard agentId == "global" else { return nil }
            let rawPath = args["path"] as? String ?? "index.md"
            let resolved = try? IOSMemoryWikiNotes.resolve(rawPath, from: args["from_path"] as? String)
            let wikiNotes = IOSMemoryPersistence.shared.markdownStore.wikiNotes
            let existingWikiContent = resolved.flatMap { path in
                wikiNotes.current(path: path)?.content
                    ?? IOSMemoryPersistence.shared.markdownStore.readDocument(relativePath: path)
            }
            let proposedWikiContent: String?
            if action == "wiki_revert", let resolved, let revId = args["revision_id"] as? String {
                proposedWikiContent = wikiNotes.history(path: resolved).first(where: { $0.id == revId })?.content
            } else {
                proposedWikiContent = args["content"] as? String
            }
            let wikiDiff: String?
            let oldWikiPreview: String?
            if let existingWikiContent, let proposedWikiContent {
                oldWikiPreview = previewText(existingWikiContent)
                wikiDiff = IOSWorkspaceStore.workspaceEditDiffPreview(
                    original: existingWikiContent,
                    edited: proposedWikiContent,
                    path: resolved ?? rawPath
                ).text
            } else {
                oldWikiPreview = nil
                wikiDiff = nil
            }
            return IOSMemoryToolApprovalPreview(
                action: action, scope: "long_term", kind: "note",
                contentPreview: previewText("页面：\(resolved ?? rawPath)\n说明：\(args["reason"] as? String ?? "")\n\(args["content"] as? String ?? "恢复版本：\(args["revision_id"] as? String ?? "")")"),
                oldContentPreview: oldWikiPreview,
                diffPreview: wikiDiff,
                targetId: nil, expectedUpdatedAt: nil
            )
        }

        if let items = args["items"] as? [[String: Any]] {
            let ids = items.compactMap { int($0["id"]) }
            let rows = IosMemoryFactory.shared.getAllRecords().filter { $0.syncAgentId == agentId }
            let allowed = Set(rows.map { Int($0.id) })
            guard (1...50).contains(ids.count), ids.count == items.count, Set(ids).isSubset(of: allowed) else { return nil }
            if action == "merge" {
                guard ids.count >= 2, let target = rows.first(where: { Int($0.id) == ids[0] }) else { return nil }
                let preview = "保留 #\(ids[0])，归档：\(ids.dropFirst().map(String.init).joined(separator: ", "))"
                return .init(action: action, scope: target.scope.wireName, kind: target.kind.wireName,
                             contentPreview: preview + "\n" + previewText(args["content"] as? String ?? "按顺序合并原文"),
                             targetId: ids[0], expectedUpdatedAt: target.updatedAt)
            }
            return .init(action: action, scope: nil, kind: nil,
                         contentPreview: ids.map(String.init).joined(separator: ", "), targetId: nil, expectedUpdatedAt: nil)
        }
        let targetId = int(args["id"])
        let targetRecord = targetId.flatMap { id in
            IosMemoryFactory.shared.getAllRecords().first(where: { $0.syncAgentId == agentId && Int($0.id) == id })
        }
        if let id = targetId, targetRecord == nil,
           IosMemoryFactory.shared.getAllRecords().contains(where: { Int($0.id) == id && $0.syncAgentId != agentId }) {
            return nil
        }
        let requestedContent = nonEmptyString(args["content"])
        let oldContentPreview: String?
        let diffPreview: String?
        if let targetRecord, ["edit", "update"].contains(action), let requestedContent {
            oldContentPreview = previewText(targetRecord.content)
            diffPreview = IOSWorkspaceStore.workspaceEditDiffPreview(
                original: targetRecord.content,
                edited: requestedContent,
                path: "memory/\(targetRecord.id)"
            ).text
        } else if let targetRecord, ["delete", "remove"].contains(action) {
            oldContentPreview = previewText(targetRecord.content)
            diffPreview = IOSWorkspaceStore.workspaceEditDiffPreview(
                original: targetRecord.content,
                edited: "",
                path: "memory/\(targetRecord.id)"
            ).text
        } else {
            oldContentPreview = nil
            diffPreview = nil
        }
        let storedContent: String? = if ["delete", "remove"].contains(action) {
            targetRecord.map { previewText($0.content) }
        } else {
            nil
        }

        let text = requestedContent.map { previewText($0) } ?? storedContent
        let privacy = requiresPrivacyConfirmation(input: input) ? "修改后这条记忆可能同步到云端。\n" : ""
        return IOSMemoryToolApprovalPreview(
            action: action,
            scope: nonEmptyString(args["scope"] ?? args["type"]),
            kind: nonEmptyString(args["kind"]),
            contentPreview: privacy.isEmpty ? text : privacy + (text ?? targetRecord.map { previewText($0.content) } ?? ""),
            oldContentPreview: oldContentPreview,
            diffPreview: diffPreview,
            targetId: targetId,
            expectedUpdatedAt: targetRecord?.updatedAt
        )
    }

    @MainActor
    private static func list(agentId: String, args: [String: Any], runtime: AgentRuntimeSetting, persistence: IOSMemoryPersistence) -> String {
        let requestedScope = (args["scope"] ?? args["type"]) as? String
        let state = args["state"] as? String ?? "active"
        let records = IosMemoryFactory.shared.getAllRecords().filter { $0.syncAgentId == agentId }
            .filter { state == "all" || $0.archived == (state == "archived") }
            .filter { record in
                guard isScopeEnabled(record.scope, runtime: runtime) else { return false }
                guard let requestedScope, requestedScope != "all" else { return true }
                return record.scope.wireName == requestedScope
            }
            .sorted { lhs, rhs in
                if lhs.pinned != rhs.pinned { return lhs.pinned && !rhs.pinned }
                if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
                return lhs.id < rhs.id
            }

        let limit = min(max(int(args["limit"]) ?? defaultListLimit, 1), maxListLimit)
        let limited = Array(records.prefix(limit))
        return json([
            "ok": true,
            "tool": "memory_tool",
            "action": "list",
            "count": limited.count,
            "total": records.count,
            "limit": limit,
            "truncated": records.count > limit,
            "memories": limited.map { listPayload($0, persistence: persistence) }
        ])
    }

    /// list 专用 payload：单条 content 超过 listContentLimit 时截断并打
    /// `truncated` 标记，避免全量列表把长记忆整段倾倒给模型。create/edit
    /// 的写回响应仍用完整 recordPayload。
    @MainActor
    private static func listPayload(_ record: MemoryRecord, persistence: IOSMemoryPersistence) -> [String: Any] {
        var payload = recordPayload(record, persistence: persistence)
        if let content = payload["content"] as? String, content.count > listContentLimit {
            payload["content"] = String(content.prefix(listContentLimit)) + "..."
            payload["truncated"] = true
        }
        return payload
    }

    /// `read`：按入参 id 精确返回单条记录；不存在时返回结构化错误并提示用
    /// list 查看可用记忆，不再走全量列表。
    @MainActor
    private static func read(agentId: String, args: [String: Any], runtime: AgentRuntimeSetting, persistence: IOSMemoryPersistence) -> String {
        guard let id = int(args["id"]) else {
            return json([
                "ok": false,
                "tool": "memory_tool",
                "action": "read",
                "error": "read requires an id"
            ])
        }
        guard let record = IosMemoryFactory.shared.getAllRecords().first(where: { $0.syncAgentId == agentId && Int($0.id) == id }) else {
            return json([
                "ok": false,
                "tool": "memory_tool",
                "action": "read",
                "error": "memory not found",
                "id": id,
                "hint": "use action \"list\" to see available memories"
            ])
        }
        guard isScopeEnabled(record.scope, runtime: runtime) else {
            return disabledScopeResult(record.scope, action: "read")
        }
        return json([
            "ok": true,
            "tool": "memory_tool",
            "action": "read",
            "memory": recordPayload(record, persistence: persistence)
        ])
    }

    /// `search`/`query`：复用 ChatMemoryContextBuilder 的召回打分（pinned/
    /// 词元重叠/时间衰减/confidence），按分排序后返回 top N（默认 10，
    /// 上限 20）。过滤契约与上下文召回对齐：无词元重叠时仅 pinned / core /
    /// feedback / 高置信 long_term user 记录参与。
    @MainActor
    private static func search(agentId: String, args: [String: Any], runtime: AgentRuntimeSetting, persistence: IOSMemoryPersistence, action: String) -> String {
        let query = nonEmptyString(args["query"] ?? args["q"] ?? args["text"])
        let limit = min(max(int(args["limit"]) ?? defaultSearchLimit, 1), maxSearchLimit)
        let requestedScope = (args["scope"] ?? args["type"]) as? String
        let state = args["state"] as? String ?? "active"
        let records = IosMemoryFactory.shared.getAllRecords().filter { $0.syncAgentId == agentId }
            .filter { state == "all" || $0.archived == (state == "archived") }
            .filter { record in
                guard isScopeEnabled(record.scope, runtime: runtime) else { return false }
                guard let requestedScope, requestedScope != "all" else { return true }
                return record.scope.wireName == requestedScope
            }
        let queryTokens = query.map { Set(ChatMemoryContextBuilder.recallTokens(from: $0)) } ?? []
        let scored = ChatMemoryContextBuilder.scoredByRelevance(records, queryText: query ?? "", now: nowMillis())
        let ranked = scored
            .filter { record, _ in
                queryTokens.isEmpty
                    || !Set(ChatMemoryContextBuilder.recallTokens(from: ChatMemoryContextBuilder.recallMatchText(record))).isDisjoint(with: queryTokens)
                    || ChatMemoryContextBuilder.isAlwaysEligible(record)
            }
            .sorted { lhs, rhs in
                if lhs.record.pinned != rhs.record.pinned { return lhs.record.pinned && !rhs.record.pinned }
                if lhs.score != rhs.score { return lhs.score > rhs.score }
                if lhs.record.updatedAt != rhs.record.updatedAt { return lhs.record.updatedAt > rhs.record.updatedAt }
                return lhs.record.id < rhs.record.id
            }
            .prefix(limit)
            .map(\.record)

        var payload: [String: Any] = [
            "ok": true,
            "tool": "memory_tool",
            "action": action,
            "count": ranked.count,
            "memories": ranked.map { recordPayload($0, persistence: persistence) }
        ]
        if let query { payload["query"] = IOSCredentialRedactor.redactCredentials(query) }
        return json(payload)
    }

    /// `status`：返回可用性摘要（各 scope 是否启用、可见/archived 记录数、
    /// 召回预算默认值），不倾倒全量 content。
    @MainActor
    private static func status(agentId: String, args: [String: Any], runtime: AgentRuntimeSetting) -> String {
        let records = IosMemoryFactory.shared.getAllRecords().filter { $0.syncAgentId == agentId }
        let recall = runtime.memoryRecall
        let scopes = [MemoryScope.core, MemoryScope.shortTerm, MemoryScope.longTerm].map { scope in
            let scopeRecords = records.filter { $0.scope == scope }
            return [
                "scope": scope.wireName,
                "enabled": isScopeEnabled(scope, runtime: runtime),
                "visible": scopeRecords.filter { !$0.archived }.count,
                "archived": scopeRecords.filter { $0.archived }.count,
            ]
        }
        let visibleRecords = records.filter { isScopeEnabled($0.scope, runtime: runtime) && !$0.archived }
        let archivedRecords = records.filter { isScopeEnabled($0.scope, runtime: runtime) && $0.archived }
        return json([
            "ok": true,
            "tool": "memory_tool",
            "action": "status",
            "available": isEnabled(runtime: runtime),
            "scopes": scopes,
            "visibleCount": visibleRecords.count,
            "archivedCount": archivedRecords.count,
            "recallDefaults": [
                "maxItems": Int(recall.maxItems),
                "maxPromptChars": Int(recall.maxPromptChars),
            ],
        ])
    }

    @MainActor
    private static func create(
        agentId: String,
        args: [String: Any],
        runtime: AgentRuntimeSetting,
        writePolicy: IOSMemoryToolWritePolicy,
        persistence: IOSMemoryPersistence
    ) -> String {
        guard case .allow = writePolicy else {
            let result = writeBlockedResult(action: "create", writePolicy: writePolicy)
            auditWrite(action: "create", args: args, writePolicy: writePolicy)
            return result
        }
        guard let content = nonEmptyString(args["content"]) else {
            IOSMemoryWriteAuditStore.shared.record(
                action: "create",
                status: "failed",
                reason: "content is required"
            )
            return json(["ok": false, "tool": "memory_tool", "action": "create", "error": "content is required"])
        }
        guard let scope = memoryScope(from: (args["scope"] ?? args["type"]) as? String) else {
            IOSMemoryWriteAuditStore.shared.record(action: "create", status: "failed", reason: "invalid memory scope")
            return json(["ok": false, "tool": "memory_tool", "action": "create", "error": "invalid memory scope"])
        }
        guard isScopeEnabled(scope, runtime: runtime) else {
            IOSMemoryWriteAuditStore.shared.record(
                action: "create",
                status: "failed",
                reason: "memory scope is disabled",
                scope: scope.wireName
            )
            return disabledScopeResult(scope, action: "create")
        }

        guard let kind = memoryKind(from: args["kind"] as? String) else {
            IOSMemoryWriteAuditStore.shared.record(action: "create", status: "failed", reason: "invalid memory kind")
            return json(["ok": false, "tool": "memory_tool", "action": "create", "error": "invalid memory kind"])
        }
        guard let supersedesIds = kotlinIntArray(args["supersedesIds"]) else {
            IOSMemoryWriteAuditStore.shared.record(action: "create", status: "failed", reason: "supersedesIds contains an out-of-range integer")
            return integerOutOfRangeResult(action: "create", field: "supersedesIds")
        }
        let confidence: Float
        if args.keys.contains("confidence") {
            guard let parsedConfidence = confidenceValue(args["confidence"]) else {
                IOSMemoryWriteAuditStore.shared.record(action: "create", status: "failed", reason: "confidence must be a finite number from 0 to 1")
                return json(["ok": false, "tool": "memory_tool", "action": "create", "error": "confidence must be a finite number from 0 to 1"])
            }
            confidence = parsedConfidence
        } else {
            confidence = 1
        }
        let previousRecords = IosMemoryFactory.shared.snapshotRecords()
        let record = IosMemoryFactory.shared.addDetailedMemory(
            scope: scope,
            kind: kind,
            content: content,
            assistantId: agentId == "global" ? bucket(for: scope) : agentId,
            sourceConversationId: nonEmptyString(args["sourceConversationId"]),
            sourceMessageIds: stringArray(args["sourceMessageIds"]),
            supersedesIds: supersedesIds,
            expiresAt: int64(args["expiresAt"]).map { KotlinLong(value: $0) },
            confidence: confidence,
            pinned: bool(args["pinned"]) ?? false,
            archived: false
        )
        let localChange = (args["local_only"] as? Bool).map { (record.id, $0) }
        guard persistence.persist(previousRecords: previousRecords, localOnlyChange: localChange, immediate: true) else {
            IOSMemoryWriteAuditStore.shared.record(action: "create", status: "failed", reason: "persistence failed")
            return json(["ok": false, "tool": "memory_tool", "action": "create", "error": "persistence failed"])
        }
        IOSMemoryWriteAuditStore.shared.record(
            action: "create",
            status: "approved",
            memoryId: Int(record.id),
            scope: record.scope.wireName,
            kind: record.kind.wireName,
            contentPreview: previewText(record.content)
        )

        return json([
            "ok": true,
            "tool": "memory_tool",
            "action": "create",
            "memory": recordPayload(record, persistence: persistence)
        ])
    }

    @MainActor
    private static func edit(
        agentId: String,
        args: [String: Any],
        runtime: AgentRuntimeSetting,
        writePolicy: IOSMemoryToolWritePolicy,
        expectedUpdatedAt: Int64?,
        persistence: IOSMemoryPersistence
    ) -> String {
        guard case .allow = writePolicy else {
            let result = writeBlockedResult(action: "edit", writePolicy: writePolicy)
            auditWrite(action: "edit", args: args, writePolicy: writePolicy)
            return result
        }
        guard let id = int(args["id"]) else {
            IOSMemoryWriteAuditStore.shared.record(action: "edit", status: "failed", reason: "id is required")
            return json(["ok": false, "tool": "memory_tool", "action": "edit", "error": "id is required"])
        }
        let previousRecords = IosMemoryFactory.shared.snapshotRecords()
        guard let existing = previousRecords.first(where: { $0.syncAgentId == agentId && Int($0.id) == id }) else {
            IOSMemoryWriteAuditStore.shared.record(action: "edit", status: "failed", reason: "memory not found", memoryId: id)
            return json(["ok": false, "tool": "memory_tool", "action": "edit", "error": "memory not found", "id": id])
        }
        guard existing.kind != .topic else {
            IOSMemoryWriteAuditStore.shared.record(action: "edit", status: "failed", reason: "topic records are managed automatically", memoryId: id)
            return json(["ok": false, "tool": "memory_tool", "action": "edit", "error": "topic records are managed automatically", "id": id])
        }
        guard !existing.archived else {
            IOSMemoryWriteAuditStore.shared.record(action: "edit", status: "failed", reason: "memory is archived", memoryId: id)
            return json(["ok": false, "tool": "memory_tool", "action": "edit", "error": "memory is archived", "id": id])
        }
        guard expectedUpdatedAt == nil || existing.updatedAt == expectedUpdatedAt else {
            IOSMemoryWriteAuditStore.shared.record(
                action: "edit",
                status: "failed",
                reason: "memory changed after approval",
                memoryId: id
            )
            return staleApprovalResult(action: "edit", id: id)
        }
        if let revision = args["revision"], int(revision) != Int(existing.updatedAt) {
            return json(["ok": false, "status": "conflict", "id": id, "revision": existing.updatedAt])
        }
        let localOnly = args["local_only"] as? Bool
        let wasLocal = persistence.isLocalOnly(id: existing.id)
        if expectedUpdatedAt == nil && needsSyncConsent(existing, wasLocal: wasLocal, args: args) {
            return json(["ok": false, "status": "requires_user_action", "id": id, "error": "允许这条记忆同步到云端需要确认"])
        }
        guard !Set(args.keys).isDisjoint(with: ["local_only","content","scope","type","kind","pinned","confidence","expiresAt",
                                               "sourceConversationId","sourceMessageIds","supersedesIds"]),
              args["pinned"] == nil || args["pinned"] is Bool,
              let content = args["content"] == nil ? existing.content : nonEmptyString(args["content"]) else {
            IOSMemoryWriteAuditStore.shared.record(action: "edit", status: "failed", reason: "invalid edit fields", memoryId: id)
            return json(["ok": false, "tool": "memory_tool", "action": "edit", "error": "invalid or missing edit fields"])
        }

        let requestedScope = (args["scope"] ?? args["type"]) as? String
        guard requestedScope == nil || memoryScope(from: requestedScope) != nil else {
            IOSMemoryWriteAuditStore.shared.record(action: "edit", status: "failed", reason: "invalid memory scope", memoryId: id)
            return json(["ok": false, "tool": "memory_tool", "action": "edit", "error": "invalid memory scope", "id": id])
        }
        let scope = requestedScope.flatMap(memoryScope) ?? existing.scope
        guard isScopeEnabled(scope, runtime: runtime) else {
            IOSMemoryWriteAuditStore.shared.record(
                action: "edit",
                status: "failed",
                reason: "memory scope is disabled",
                memoryId: id,
                scope: scope.wireName
            )
            return disabledScopeResult(scope, action: "edit")
        }

        let requestedKind = args["kind"] as? String
        guard requestedKind == nil || memoryKind(from: requestedKind) != nil else {
            IOSMemoryWriteAuditStore.shared.record(action: "edit", status: "failed", reason: "invalid memory kind", memoryId: id)
            return json(["ok": false, "tool": "memory_tool", "action": "edit", "error": "invalid memory kind", "id": id])
        }
        let kind = requestedKind.flatMap(memoryKind) ?? existing.kind
        let sourceMessageIds = args.keys.contains("sourceMessageIds")
            ? stringArray(args["sourceMessageIds"])
            : existing.sourceMessageIds
        let supersedesIds: [KotlinInt]
        if args.keys.contains("supersedesIds") {
            guard let parsedSupersedesIds = kotlinIntArray(args["supersedesIds"]) else {
                IOSMemoryWriteAuditStore.shared.record(
                    action: "edit",
                    status: "failed",
                    reason: "supersedesIds contains an out-of-range integer",
                    memoryId: id
                )
                return integerOutOfRangeResult(action: "edit", field: "supersedesIds")
            }
            supersedesIds = parsedSupersedesIds
        } else {
            supersedesIds = existing.supersedesIds
        }
        let confidence: Float
        if args.keys.contains("confidence") {
            guard let parsedConfidence = confidenceValue(args["confidence"]) else {
                IOSMemoryWriteAuditStore.shared.record(action: "edit", status: "failed", reason: "confidence must be a finite number from 0 to 1", memoryId: id)
                return json(["ok": false, "tool": "memory_tool", "action": "edit", "error": "confidence must be a finite number from 0 to 1", "id": id])
            }
            confidence = parsedConfidence
        } else {
            confidence = existing.confidence
        }
        guard existing.updatedAt < .max else { return json(["ok": false, "status": "conflict", "id": id]) }
        let updatedAt = max(nowMillis(), existing.updatedAt + 1)
        let updated = MemoryRecord(
            id: existing.id,
            content: content,
            scope: scope,
            kind: kind,
            assistantId: existing.isBotMemory ? existing.assistantId : bucket(for: scope),
            sourceConversationId: args.keys.contains("sourceConversationId")
                ? nonEmptyString(args["sourceConversationId"])
                : existing.sourceConversationId,
            sourceMessageIds: sourceMessageIds,
            supersedesIds: supersedesIds,
            expiresAt: args.keys.contains("expiresAt")
                ? int64(args["expiresAt"]).map { KotlinLong(value: $0) }
                : existing.expiresAt,
            confidence: confidence,
            pinned: bool(args["pinned"]) ?? existing.pinned,
            archived: existing.archived,
            createdAt: existing.createdAt,
            updatedAt: updatedAt,
            lastUsedAt: existing.lastUsedAt,
            topicTitle: existing.topicTitle,
            memberIds: existing.memberIds,
            lastReinforcedAt: existing.lastReinforcedAt,
            originDeviceId: content == existing.content ? existing.originDeviceId : nil,
            originDeviceName: content == existing.content ? existing.originDeviceName : nil
        )

        if (localOnly ?? wasLocal) == wasLocal, existing.content == updated.content, existing.scope == updated.scope, existing.kind == updated.kind,
           existing.pinned == updated.pinned, existing.confidence == updated.confidence,
           existing.expiresAt == updated.expiresAt, existing.sourceConversationId == updated.sourceConversationId,
           existing.sourceMessageIds == updated.sourceMessageIds, existing.supersedesIds == updated.supersedesIds {
            return json(["ok": true, "action": "edit", "status": "unchanged", "memory": recordPayload(existing, persistence: persistence)])
        }
        guard let saved = IosMemoryFactory.shared.updateRecord(record: updated) else {
            IOSMemoryWriteAuditStore.shared.record(action: "edit", status: "failed", reason: "memory not found", memoryId: id)
            return json(["ok": false, "tool": "memory_tool", "action": "edit", "error": "memory not found", "id": id])
        }
        let localChange = localOnly.map { (saved.id, $0) }
        guard persistence.persist(previousRecords: previousRecords, localOnlyChange: localChange, immediate: true) else {
            IOSMemoryWriteAuditStore.shared.record(action: "edit", status: "failed", reason: "persistence failed", memoryId: id)
            return json(["ok": false, "tool": "memory_tool", "action": "edit", "error": "persistence failed", "id": id])
        }
        if expectedUpdatedAt != nil && (localOnly ?? wasLocal) == wasLocal {
            IOSMemoryRecordUndoStore.shared.recordPriorValue(
                existing: existing, action: "edit", resultingUpdatedAt: saved.updatedAt
            )
        } else {
            IOSMemoryRecordUndoStore.shared.removeEntry(for: id)
        }
        IOSMemoryWriteAuditStore.shared.record(
            action: "edit",
            status: "approved",
            memoryId: id,
            scope: saved.scope.wireName,
            kind: saved.kind.wireName,
            contentPreview: previewText(saved.content)
        )

        return json([
            "ok": true,
            "tool": "memory_tool",
            "action": "edit",
            "undo_token": IOSMemoryRecordUndoStore.shared.entry(for: id)?.token as Any? ?? NSNull(),
            "memory": recordPayload(saved, persistence: persistence)
        ])
    }

    @MainActor
    private static func changeState(action: String, agentId: String, args: [String: Any],
                                    writePolicy: IOSMemoryToolWritePolicy, expectedUpdatedAt: Int64?,
                                    persistence: IOSMemoryPersistence, runtime: AgentRuntimeSetting) -> String {
        guard case .allow = writePolicy else {
            auditWrite(action: action, args: args, writePolicy: writePolicy)
            return writeBlockedResult(action: action, writePolicy: writePolicy)
        }
        let batch = args["items"] as? [[String: Any]]
        let items = batch ?? [args]
        let ids = items.compactMap { int($0["id"]).flatMap(Int32.init(exactly:)) }
        guard (args["items"] == nil || (batch != nil && args["id"] == nil && args["revision"] == nil)),
              (1...50).contains(items.count), ids.count == items.count, Set(ids).count == ids.count,
              items.allSatisfy({ $0["revision"] == nil || int($0["revision"]) != nil }) else {
            return json(["ok": false, "error": "Provide one id or 1–50 distinct items with id and optional revision"])
        }
        let prior = IosMemoryFactory.shared.snapshotRecords()
        let owned = Dictionary(uniqueKeysWithValues: prior.filter { $0.syncAgentId == agentId }.map { ($0.id, $0) })
        let dryRun = args["dry_run"] as? Bool == true
        let now = nowMillis()
        var changes: [Int32: MemoryRecord] = [:]
        var statuses: [Int32: String] = [:]
        let merging = action == "merge"
        if merging && ids.count < 2 {
            return json(["ok": false, "error": "merge requires items with the target first and at least one source"])
        }
        for (id, item) in zip(ids, items) {
            guard let old = owned[id] else { statuses[id] = "not_found"; continue }
            guard old.kind != .topic else { statuses[id] = "unsupported"; continue }
            if let expectedUpdatedAt, id == ids[0], expectedUpdatedAt != old.updatedAt {
                return staleApprovalResult(action: action, id: Int(id))
            }
            if old.updatedAt == .max || (item["revision"] != nil && int(item["revision"]) != Int(old.updatedAt)) {
                statuses[id] = "conflict"
                continue
            }
            if merging && !isScopeEnabled(old.scope, runtime: runtime) { statuses[id] = "disabled" }
        }

        var mergedContent: String?
        if merging {
            // A merge is indivisible. Never archive sources if the target or any source failed validation.
            if !statuses.isEmpty {
                for id in ids where statuses[id] == nil { statuses[id] = "skipped" }
            } else if let target = owned[ids[0]] {
                let sources = ids.dropFirst().compactMap { owned[$0] }
                let previous = Set(target.supersedesIds.map { $0.int32Value })
                guard !target.archived else { return json(["ok": false, "error": "target is archived"]) }
                if sources.allSatisfy({ $0.archived && previous.contains($0.id) }) {
                    for id in ids { statuses[id] = "unchanged" }
                } else {
                    guard !sources.contains(where: \.archived) else {
                        return json(["ok": false, "error": "merge requires active sources"])
                    }
                    let requiresLocal = sources.contains { source in
                        persistence.isLocalOnly(id: source.id) ||
                            (target.scope != .shortTerm && !IOSMemoryPersistence.isSyncEligibleRecord(source, localOnly: false))
                    }
                    if requiresLocal && !persistence.isLocalOnly(id: target.id) {
                        return json(["ok": false, "error": "仅本机记忆不能合入可同步目标，请先将目标设为仅本机"])
                    }
                    let content = args["content"] ?? ([target] + sources).map(\.content).joined(separator: "\n")
                    guard let text = nonEmptyString(content) else {
                        return json(["ok": false, "error": "merged content must be nonempty"])
                    }
                    mergedContent = text
                }
            }
        }
        for id in ids where statuses[id] == nil {
            guard let old = owned[id] else { continue }
            let target = merging && id == ids[0]
            let pinning = action == "pin" || action == "unpin"
            let pin = pinning ? action == "pin" : old.pinned
            let archive = pinning ? old.archived : !target && action != "unarchive"
            guard target || pin != old.pinned || archive != old.archived else { statuses[id] = "unchanged"; continue }
            statuses[id] = dryRun ? "would_change" : "updated"
            if dryRun { continue }
            let expired = action == "unarchive" && (old.expiresAt?.int64Value ?? .max) <= now
            let content = target ? (mergedContent ?? old.content) : old.content
            var supersedes = old.supersedesIds
            if target {
                let combined = Set(supersedes.map { $0.int32Value }).union(ids.dropFirst())
                supersedes = combined.sorted().map { KotlinInt(value: $0) }
            }
            changes[id] = MemoryRecord(
                id: id, content: content, scope: old.scope, kind: old.kind, assistantId: old.assistantId,
                sourceConversationId: old.sourceConversationId, sourceMessageIds: old.sourceMessageIds,
                supersedesIds: supersedes, expiresAt: expired ? nil : old.expiresAt,
                confidence: old.confidence, pinned: pin, archived: archive, createdAt: old.createdAt,
                updatedAt: max(old.updatedAt + 1, now), lastUsedAt: old.lastUsedAt, topicTitle: old.topicTitle,
                memberIds: old.memberIds, lastReinforcedAt: old.lastReinforcedAt,
                originDeviceId: content == old.content ? old.originDeviceId : nil,
                originDeviceName: content == old.content ? old.originDeviceName : nil)
        }
        if !changes.isEmpty {
            for record in changes.values { _ = IosMemoryFactory.shared.updateRecord(record: record) }
            if merging && agentId == "global" {
                for source in ids.dropFirst() {
                    IosMemoryFactory.shared.replaceTopicMember(oldId: source, newId: ids[0])
                }
            }
            let saved = persistence.persist(previousRecords: prior, immediate: true)
            for (id, updated) in changes {
                if !saved { statuses[id] = "failed" }
                else if action == "delete", let old = owned[id] {
                    IOSMemoryRecordUndoStore.shared.recordPriorValue(existing: old, action: action, resultingUpdatedAt: updated.updatedAt)
                } else { IOSMemoryRecordUndoStore.shared.removeEntry(for: Int(id)) }
                IOSMemoryWriteAuditStore.shared.record(action: action, status: saved ? "approved" : "failed", memoryId: Int(id))
            }
            if !saved { changes.removeAll() }
        }
        let cloud = MacGatewayStore.shared.slot(for: .cloud)
        let results: [[String: Any]] = ids.map { id in
            let row = changes[id] ?? owned[id]
            let status = statuses[id] ?? "failed"
            let sync: String
            if status == "conflict" { sync = "conflict" }
            else if row == nil || status == "failed" { sync = "failed" }
            else if let row, !IOSMemoryPersistence.isSyncEligibleRecord(row, localOnly: persistence.isLocalOnly(id: id)) { sync = "local_only" }
            else if persistence.syncMeta(for: id)?.rejected == true { sync = "failed" }
            else if !cloud.cloudFullMemorySyncEnabled && (!cloud.isCloudMemorySyncEnabled || agentId != "global") { sync = "disabled" }
            else if let meta = persistence.syncMeta(for: id), meta.syncedRev > 0 && !meta.dirty { sync = "synced" }
            else { sync = "pending" }
            return ["id": Int(id), "status": status, "archived": row?.archived as Any? ?? NSNull(),
                    "revision": row?.updatedAt as Any? ?? NSNull(), "sync": sync]
        }
        let ok = statuses.values.allSatisfy { ["updated", "unchanged", "would_change"].contains($0) }
        var output: [String: Any] = ["ok": ok, "tool": "memory_tool", "action": action, "results": results]
        if merging, ok, let target = changes[ids[0]] ?? owned[ids[0]] {
            output["memory"] = recordPayload(target, persistence: persistence)
        }
        if dryRun { output["dry_run"] = true }
        if !ok { output["error"] = "Check individual memory results" }
        if ids.count == 1 { output.merge(results[0]) { _, new in new } }
        if action == "delete" {
            output["effect"] = "archive"
            output["permanent"] = false
            if ok { output["undo_token"] = IOSMemoryRecordUndoStore.shared.entry(for: Int(ids[0]))?.token }
        }
        return json(output)
    }

    /// Reverts the last recorded `edit` or `delete` on `memoryId` ONLY when a
    /// prior value was captured before the mutation (never for `create`).
    @MainActor
    @discardableResult
    static func revertLastRecordMutation(
        memoryId: Int,
        expectedToken: String? = nil,
        persistence: IOSMemoryPersistence = .shared,
        conversationId: String? = nil,
        bots: SpecialistBotStore = .shared
    ) -> [String: Any] {
        guard let agentId = allowedAgentId(for: conversationId, bots: bots),
              let entry = IOSMemoryRecordUndoStore.shared.entry(for: memoryId),
              entry.previousRecord.syncAgentId == agentId else {
            return [
                "ok": false,
                "id": memoryId,
                "error": "No prior memory value recorded for rollback."
            ]
        }
        guard expectedToken == nil || entry.token == expectedToken else {
            return ["ok": false, "conflict": true, "error": "A newer memory change exists; undo refused."]
        }
        let previousRecords = IosMemoryFactory.shared.snapshotRecords()
        if entry.action == "edit" {
            guard let live = previousRecords.first(where: { $0.syncAgentId == agentId && Int($0.id) == memoryId }),
                  live.updatedAt == entry.resultingUpdatedAt else {
                return [
                    "ok": false,
                    "conflict": true,
                    "id": memoryId,
                    "error": "Memory changed after the recorded edit; rollback refused."
                ]
            }
            guard IosMemoryFactory.shared.updateRecord(record: entry.previousRecord) != nil,
                  persistence.persist(previousRecords: previousRecords) else {
                return ["ok": false, "id": memoryId, "error": "Failed to restore edited memory."]
            }
        } else if entry.action == "delete" {
            guard let live = previousRecords.first(where: { $0.syncAgentId == agentId && Int($0.id) == memoryId }),
                  live.archived, live.updatedAt == entry.resultingUpdatedAt else {
                return ["ok": false, "conflict": true, "id": memoryId, "error": "Memory changed after deletion; restore refused."]
            }
            guard IosMemoryFactory.shared.restoreMemory(id: Int32(memoryId), now: nowMillis()) != nil,
                  persistence.persist(previousRecords: previousRecords) else {
                return ["ok": false, "id": memoryId, "error": "Failed to restore archived memory."]
            }
        } else {
            return ["ok": false, "id": memoryId, "error": "Unsupported rollback action: \(entry.action)."]
        }
        IOSMemoryRecordUndoStore.shared.removeEntry(for: memoryId)
        IOSMemoryWriteAuditStore.shared.record(
            action: "revert_\(entry.action)",
            status: "approved",
            memoryId: memoryId,
            scope: entry.previousRecord.scope.wireName,
            kind: entry.previousRecord.kind.wireName,
            contentPreview: previewText(entry.previousRecord.content)
        )
        return [
            "ok": true,
            "reverted": true,
            "id": memoryId,
            "action": entry.action
        ]
    }

    private static func writeBlockedResult(action: String, writePolicy: IOSMemoryToolWritePolicy) -> String {
        switch writePolicy {
        case .allow:
            json(["ok": false, "tool": "memory_tool", "action": action, "error": "unexpected write policy"])
        case .needsUserAction(let reason):
            json([
                "ok": false,
                "tool": "memory_tool",
                "action": action,
                "needs_user_action": true,
                "policy": "foreground_required",
                "reason": reason
            ])
        case .denied(let reason):
            json([
                "ok": false,
                "tool": "memory_tool",
                "action": action,
                "denied": true,
                "policy": "disabled",
                "reason": reason
            ])
        case .deniedByUser(let reason):
            json([
                "ok": false,
                "tool": "memory_tool",
                "action": action,
                "denied": true,
                "policy": "user_denied",
                "reason": reason
            ])
        }
    }

    private static func staleApprovalResult(action: String, id: Int) -> String {
        json([
            "ok": false,
            "tool": "memory_tool",
            "action": action,
            "error": "memory changed after approval",
            "code": "stale_memory",
            "id": id,
        ])
    }

    @MainActor
    private static func auditWrite(
        action: String,
        args: [String: Any],
        writePolicy: IOSMemoryToolWritePolicy
    ) {
        let status: String
        let reason: String
        switch writePolicy {
        case .allow:
            status = "unexpected"
            reason = ""
        case .needsUserAction(let message):
            status = "needs_user_action"
            reason = message
        case .denied(let message):
            status = "denied"
            reason = message
        case .deniedByUser(let message):
            status = "denied_by_user"
            reason = message
        }
        IOSMemoryWriteAuditStore.shared.record(
            action: action,
            status: status,
            reason: reason,
            memoryId: int(args["id"]),
            scope: nonEmptyString(args["scope"] ?? args["type"]),
            kind: nonEmptyString(args["kind"])
        )
    }

    private static func disabledScopeResult(_ scope: MemoryScope, action: String) -> String {
        json([
            "ok": false,
            "tool": "memory_tool",
            "action": action,
            "scope": scope.wireName,
            "error": "memory scope is disabled"
        ])
    }

    private static func isScopeEnabled(_ scope: MemoryScope, runtime: AgentRuntimeSetting) -> Bool {
        if scope == MemoryScope.core { return runtime.enableCoreMemory }
        if scope == MemoryScope.shortTerm { return runtime.enableShortTermMemory }
        if scope == MemoryScope.longTerm { return runtime.enableLongTermMemory }
        return false
    }

    private static func memoryScope(from wireName: String?) -> MemoryScope? {
        switch wireName {
        case "core":
            MemoryScope.core
        case "short_term":
            MemoryScope.shortTerm
        case "long_term", nil:
            MemoryScope.longTerm
        default:
            nil
        }
    }

    private static func memoryKind(from wireName: String?) -> MemoryKind? {
        switch wireName {
        case "user":
            MemoryKind.user
        case "feedback":
            MemoryKind.feedback
        case "project":
            MemoryKind.project
        case "reference":
            MemoryKind.reference
        case "routine":
            MemoryKind.routine
        case "note", nil:
            MemoryKind.note
        default:
            nil
        }
    }

    private static func bucket(for scope: MemoryScope) -> String {
        if scope == MemoryScope.core { return IosMemoryFactory.shared.GLOBAL_MEMORY_ID }
        if scope == MemoryScope.shortTerm { return IosMemoryFactory.shared.SHORT_TERM_MEMORY_ID }
        return IosMemoryFactory.shared.LONG_TERM_MEMORY_ID
    }

    @MainActor
    private static func recordPayload(_ record: MemoryRecord, persistence: IOSMemoryPersistence) -> [String: Any] {
        var payload: [String: Any] = [
            "id": Int(record.id),
            "type": record.scope.wireName,
            "scope": record.scope.wireName,
            "kind": record.kind.wireName,
            "content": record.content,
            "assistantId": record.assistantId,
            "confidence": Double(record.confidence),
            "pinned": record.pinned,
            "archived": record.archived,
            "local_only": persistence.isLocalOnly(id: record.id),
            "createdAt": record.createdAt,
            "revision": record.updatedAt,
            "updatedAt": record.updatedAt
        ]
        if let sourceConversationId = record.sourceConversationId {
            payload["sourceConversationId"] = sourceConversationId
        }
        let sourceMessageIds = record.sourceMessageIds
        if !sourceMessageIds.isEmpty {
            payload["sourceMessageIds"] = sourceMessageIds
        }
        let supersedesIds = record.supersedesIds.map { Int(truncating: $0) }
        if !supersedesIds.isEmpty {
            payload["supersedesIds"] = supersedesIds
        }
        if let expiresAt = record.expiresAt?.int64Value {
            payload["expiresAt"] = expiresAt
        }
        if let lastUsedAt = record.lastUsedAt?.int64Value {
            payload["lastUsedAt"] = lastUsedAt
        }
        if let topicTitle = record.topicTitle {
            payload["topicTitle"] = topicTitle
        }
        let memberIds = record.memberIds.map { Int(truncating: $0) }
        if !memberIds.isEmpty {
            payload["memberIds"] = memberIds
        }
        return IOSCredentialRedactor.redactToolPayload(payload)
    }

    private static func jsonObject(_ string: String) -> [String: Any]? {
        guard let data = string.data(using: .utf8) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    private static func action(from args: [String: Any]) -> String {
        ((args["action"] ?? args["operation"] ?? args["op"]) as? String ?? "list").lowercased()
    }

    private static func json(_ object: [String: Any]) -> String {
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
              let text = String(data: data, encoding: .utf8) else {
            return #"{"ok":false,"tool":"memory_tool","error":"failed to encode result"}"#
        }
        return text
    }

    private static func nonEmptyString(_ value: Any?) -> String? {
        guard let text = value as? String else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func previewText(_ text: String, maxLength: Int = 180) -> String {
        let normalized = IOSCredentialRedactor.redactCredentials(text)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\n", with: " ")
        guard normalized.count > maxLength else { return normalized }
        return String(normalized.prefix(maxLength)) + "..."
    }

    private static func stringArray(_ value: Any?) -> [String] {
        (value as? [Any])?.compactMap { $0 as? String } ?? []
    }

    private static func kotlinIntArray(_ value: Any?) -> [KotlinInt]? {
        guard let value else { return [] }
        guard let items = value as? [Any] else { return nil }
        var result: [KotlinInt] = []
        for item in items {
            guard let value = int(item) else { return nil }
            guard let exactValue = Int32(exactly: value) else { return nil }
            result.append(KotlinInt(value: exactValue))
        }
        return result
    }

    private static func integerOutOfRangeResult(action: String, field: String) -> String {
        json([
            "ok": false,
            "tool": "memory_tool",
            "action": action,
            "code": "integer_out_of_range",
            "field": field,
            "error": "\(field) must contain only 32-bit signed integers",
        ])
    }

    private static func int(_ value: Any?) -> Int? {
        if let number = value as? NSNumber {
            guard CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
            return Int(number.stringValue)
        }
        if let int = value as? Int { return int }
        if let string = value as? String { return Int(string) }
        return nil
    }

    private static func int64(_ value: Any?) -> Int64? {
        if let int64 = value as? Int64 { return int64 }
        if let number = value as? NSNumber { return number.int64Value }
        if let string = value as? String { return Int64(string) }
        return nil
    }

    private static func confidenceValue(_ value: Any?) -> Float? {
        let parsed: Float?
        if let number = value as? NSNumber {
            guard CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
            parsed = number.floatValue
        } else if let float = value as? Float {
            parsed = float
        } else if let string = value as? String {
            parsed = Float(string)
        } else {
            parsed = nil
        }
        guard let parsed, parsed.isFinite, (0...1).contains(parsed) else { return nil }
        return parsed
    }

    private static func bool(_ value: Any?) -> Bool? {
        if let bool = value as? Bool { return bool }
        if let number = value as? NSNumber { return number.boolValue }
        if let string = value as? String {
            switch string.lowercased() {
            case "true", "1", "yes":
                return true
            case "false", "0", "no":
                return false
            default:
                return nil
            }
        }
        return nil
    }

    private static func nowMillis() -> Int64 {
        Int64(Date().timeIntervalSince1970 * 1000)
    }
}

/// Consolidated user profile (Letta-style core block) compiled by the model
/// dream pass from preference memories. Injected in place of the records it
/// covers, but only while every covered record is unchanged — otherwise it may
/// state superseded facts and recall falls back to the individual records.
struct IOSMemoryProfile: Codable, Equatable {
    struct Item: Codable, Equatable {
        let text: String
        let memoryIds: [Int]
    }

    let items: [Item]
    /// updatedAt of every covered record (keyed by id) when compiled.
    let sourceVersions: [String: Int64]
    let generatedAt: Int64
    /// updatedAt of every preference record the model was shown, covered or
    /// not, so a deliberately omitted one does not force a daily recompile.
    var evaluatedSourceVersions: [String: Int64]? = nil

    var evaluatedVersions: [String: Int64] { evaluatedSourceVersions ?? sourceVersions }

    var coveredIds: Set<Int> { Set(sourceVersions.keys.compactMap { Int($0) }) }

    /// The covered records when the profile is still accurate for `records`;
    /// nil once any covered record changed, was archived or deleted, expired,
    /// or is outside `records` (e.g. its scope was switched off).
    func coveredRecords(in records: [MemoryRecord], now: Int64) -> [MemoryRecord]? {
        guard !items.isEmpty, !sourceVersions.isEmpty else { return nil }
        var byId: [Int: MemoryRecord] = [:]
        for record in records { byId[Int(record.id)] = record }
        var covered: [MemoryRecord] = []
        for (key, version) in sourceVersions.sorted(by: { $0.key < $1.key }) {
            guard let id = Int(key), let record = byId[id], !record.archived, !record.isBotMemory,
                  (record.originDeviceId ?? "").isEmpty,
                  record.updatedAt == version,
                  (record.expiresAt?.int64Value ?? Int64.max) > now else { return nil }
            covered.append(record)
        }
        return covered
    }
}

/// [Slice 6] iOS-local persistence for memories.
///
/// The KMP `IosMemoryFactory` is a pure in-memory StateFlow (no file IO). This
/// Swift wrapper adds real persistence to `Documents/memories/memories.json`:
///   - `load()` at app startup reads the file and calls
///     `IosMemoryFactory.shared.replaceAll(records:)` to seed the store.
///   - `persist()` is called after each mutation (add/update/delete) to write
///     `IosMemoryFactory.shared.snapshotRecords()` to disk (atomic write).
///
/// Because `MemoryRecord` is a KMP class (not Swift Codable), we round-trip
/// through a Codable Swift mirror (`PersistedMemoryRecord`) that maps the same
/// fields and the `MemoryScope`/`MemoryKind` enums (serialized by their
/// serialName to stay compatible with Android/KMP's @Serializable form).
///
/// A write failure rolls the KMP store back to the caller-provided snapshot so
/// memory state never claims a mutation that was not durably written.
extension MemoryRecord {
    var isBotMemory: Bool { assistantId.hasPrefix("bot:") }
    var syncAgentId: String { isBotMemory ? assistantId : "global" }
}

struct IOSMemorySyncMeta: Equatable, Sendable {
    // A lost response can leave the first upload on the server before we know its revision.
    var uploadAttempted = false
    // A rejected edit stops retries but does not invalidate the previous server revision.
    var rejected = false
    var uid: String
    var syncedRev: Int64
    var dirty: Bool
    var localOnly: Bool
}

struct IOSMemoryTombstone: Equatable, Sendable {
    var id: Int
    var uid: String
    var scope: String
    var kind: String
    var assistantId: String
    var syncedRev: Int64
    var dirty: Bool
    var localOnly: Bool
    var updatedAt: Int64
    var deletedConfirmedAtMs: Int64?
}

private let sensitiveMemoryRegexes: [NSRegularExpression] = {
    let patterns = [
        #"(?i)(password|passwd|secret|api[_\s-]?key|access[_\s-]?token|refresh[_\s-]?token|private[_\s-]?key|webhook[_\s-]?secret|bot[_\s-]?token|app[_\s-]?secret|验证码|otp|口令|密码|银行卡|身份证)"#,
        #"\bsk-[A-Za-z0-9_\-]{12,}"#,
        #"\b(?:gh[pousr]_[A-Za-z0-9]{12,}|glpat-[A-Za-z0-9_\-]{12,}|xox[abprs]-[A-Za-z0-9\-]{10,})"#,
        #"\b(?:AKIA[0-9A-Z]{16}|AIza[0-9A-Za-z_\-]{24,})"#,
        IOSCredentialRedactor.googleAuthorizationKeyPattern,
        #"\beyJ[A-Za-z0-9_\-]{8,}\.[A-Za-z0-9_\-]{8,}\.[A-Za-z0-9_\-]{8,}"#,
        #"whsec_[0-9a-f]{64}"#,
        #"(?i)\b(?:Bearer|Basic)\s+[A-Za-z0-9._~+/=\-]{8,}"#,
    ]
    return patterns.compactMap { try? NSRegularExpression(pattern: $0) }
}()

/// Sensitive-content filter shared across iOS memory cloud sync (matches cloud/macOS rules).
func isSensitiveMemoryContent(_ content: String) -> Bool {
    let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return false }
    let lowered = trimmed.lowercased()
    if lowered.contains("<redacted>")
        || lowered.contains("[redacted]")
        || trimmed.contains("«已脱敏»")
        || trimmed.contains(IOSCredentialRedactor.mask)
    {
        return true
    }
    let range = NSRange(trimmed.startIndex..., in: trimmed)
    for regex in sensitiveMemoryRegexes {
        if regex.firstMatch(in: trimmed, range: range) != nil {
            return true
        }
    }
    return false
}

@Observable
@MainActor
final class IOSMemoryPersistence {

    enum LoadState: Equatable {
        case notLoaded
        case loaded
        case missing
        case unreadable
    }

    static let shared = IOSMemoryPersistence()

    private let fileURL: URL
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder
    @ObservationIgnored private let asyncDebouncedWrites: Bool
    @ObservationIgnored private let recordsSnapshotFile: DebouncedSnapshotFile?
    @ObservationIgnored private let profileSnapshotFile: DebouncedSnapshotFile?
    @ObservationIgnored private var pendingPersistedRecords: [PersistedMemoryRecord]?
    @ObservationIgnored private var pendingProfileWrite: IOSMemoryProfile?
    @ObservationIgnored private var hasPendingProfileDelete = false
    @ObservationIgnored private var hydrationTask: Task<Void, Never>?
    @ObservationIgnored private var markdownSyncTask: Task<Void, Never>?
    @ObservationIgnored nonisolated(unsafe) private var backgroundObserver: NSObjectProtocol?
    /// Derived Markdown documents (index.md + topics/) next to memories.json.
    let markdownStore: IOSMemoryMarkdownStore
    let events: IOSMemoryEventStore
    let experiences: IOSAgentExperienceStore
    let health: IOSMemoryHealthStore
    var wikiNotes: IOSMemoryWikiNotes { markdownStore.wikiNotes }
    private(set) var records: [MemoryRecord] = []
    /// Derived profile (memories/profile.json). Losing it only costs a
    /// regeneration, so read/write failures never block the record store.
    private(set) var profile: IOSMemoryProfile?
    private(set) var revision: Int = 0
    private(set) var loadState: LoadState = .notLoaded
    private(set) var lastErrorMessage: String?
    private(set) var syncMetaById: [Int32: IOSMemorySyncMeta] = [:]
    private(set) var tombstones: [IOSMemoryTombstone] = []
    @ObservationIgnored var localSyncDeviceId: String?
    @ObservationIgnored private var needsSyncPreparation = true
    @ObservationIgnored var onLocalSyncableMutation: (() -> Void)?

    init(
        fileURL: URL,
        encoder: JSONEncoder = JSONEncoder(),
        decoder: JSONDecoder = JSONDecoder(),
        asyncDebouncedWrites: Bool = false
    ) {
        self.fileURL = fileURL
        self.encoder = encoder
        self.decoder = decoder
        self.asyncDebouncedWrites = asyncDebouncedWrites
        if asyncDebouncedWrites {
            let recFile = DebouncedSnapshotFile(url: fileURL)
            recFile.delay = .milliseconds(300)
            self.recordsSnapshotFile = recFile
            let profFile = DebouncedSnapshotFile(
                url: fileURL.deletingLastPathComponent().appendingPathComponent("profile.json", isDirectory: false)
            )
            profFile.delay = .milliseconds(300)
            self.profileSnapshotFile = profFile
        } else {
            self.recordsSnapshotFile = nil
            self.profileSnapshotFile = nil
        }
        self.markdownStore = IOSMemoryMarkdownStore(directory: fileURL.deletingLastPathComponent())
        self.events = IOSMemoryEventStore(
            directory: fileURL.deletingLastPathComponent(),
            deferInitialLoad: asyncDebouncedWrites,
            asyncDebouncedWrites: asyncDebouncedWrites
        )
        self.experiences = IOSAgentExperienceStore(directory: fileURL.deletingLastPathComponent())
        self.health = IOSMemoryHealthStore(
            directory: fileURL.deletingLastPathComponent(),
            deferInitialLoad: asyncDebouncedWrites,
            asyncDebouncedWrites: asyncDebouncedWrites
        )
        records = IosMemoryFactory.shared.getAllRecords()
        if asyncDebouncedWrites {
            installBackgroundFlushObserver()
        }
    }

    private init() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        let url = docs.appendingPathComponent("memories", isDirectory: true)
            .appendingPathComponent("memories.json", isDirectory: false)
        self.fileURL = url
        self.encoder = JSONEncoder()
        self.decoder = JSONDecoder()
        self.asyncDebouncedWrites = true
        let recFile = DebouncedSnapshotFile(url: url)
        recFile.delay = .milliseconds(300)
        self.recordsSnapshotFile = recFile
        let profFile = DebouncedSnapshotFile(
            url: url.deletingLastPathComponent().appendingPathComponent("profile.json", isDirectory: false)
        )
        profFile.delay = .milliseconds(300)
        self.profileSnapshotFile = profFile
        markdownStore = IOSMemoryMarkdownStore(directory: url.deletingLastPathComponent())
        events = IOSMemoryEventStore(
            directory: url.deletingLastPathComponent(),
            deferInitialLoad: true,
            asyncDebouncedWrites: true
        )
        experiences = IOSAgentExperienceStore(directory: url.deletingLastPathComponent())
        health = IOSMemoryHealthStore(
            directory: url.deletingLastPathComponent(),
            deferInitialLoad: true,
            asyncDebouncedWrites: true
        )
        records = IosMemoryFactory.shared.getAllRecords()
        installBackgroundFlushObserver()
    }

    deinit {
        if let observer = backgroundObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    private func installBackgroundFlushObserver() {
        backgroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.flushPendingWritesSync()
            }
        }
    }

    /// Starts non-blocking background hydration for cold launch so frame 1 performs zero sync disk I/O.
    func startAsyncHydrationIfNeeded() {
        guard loadState == .notLoaded, hydrationTask == nil else { return }
        let memoriesURL = fileURL
        let profURL = profileURL
        hydrationTask = Task { @MainActor [weak self] in
            enum DiskLoadOutcome: @unchecked Sendable {
                case missing(IOSMemoryProfile?)
                case loaded([PersistedMemoryRecord], IOSMemoryProfile?)
                case unreadable(IOSMemoryProfile?)
            }
            let outcome: DiskLoadOutcome = await Task.detached(priority: .userInitiated) {
                let bgDecoder = JSONDecoder()
                let decodedProfile = (try? Data(contentsOf: profURL))
                    .flatMap { try? bgDecoder.decode(IOSMemoryProfile.self, from: $0) }
                guard FileManager.default.fileExists(atPath: memoriesURL.path) else {
                    return .missing(decodedProfile)
                }
                do {
                    let data = try Data(contentsOf: memoriesURL)
                    let persisted = try bgDecoder.decode([PersistedMemoryRecord].self, from: data)
                    return .loaded(persisted, decodedProfile)
                } catch {
                    return .unreadable(decodedProfile)
                }
            }.value

            guard let self else { return }
            defer { self.hydrationTask = nil }
            guard self.loadState == .notLoaded else { return }
            self.needsSyncPreparation = true
            switch outcome {
            case .missing(let decodedProfile):
                self.profile = decodedProfile
                IosMemoryFactory.shared.replaceAll(records: [])
                self.syncMetaById = [:]
                self.tombstones = []
                self.loadState = .missing
                self.lastErrorMessage = nil
                self.refresh()
                self.scheduleMarkdownSync(records: [], profile: decodedProfile)
            case .loaded(let persisted, let decodedProfile):
                self.profile = decodedProfile
                do {
                    let (liveRecords, loadedMeta, loadedTombstones) = try Self.materializePersistedRecords(persisted)
                    IosMemoryFactory.shared.replaceAll(records: liveRecords)
                    self.syncMetaById = loadedMeta
                    self.tombstones = loadedTombstones
                    self.records = liveRecords
                    self.revision += 1
                    self.loadState = .loaded
                    self.lastErrorMessage = nil
                    self.scheduleMarkdownSync(records: liveRecords, profile: decodedProfile)
                } catch {
                    self.loadState = .unreadable
                    self.lastErrorMessage = "无法读取现有记忆，已停止写入以保护原文件。"
                }
            case .unreadable(let decodedProfile):
                self.profile = decodedProfile
                self.loadState = .unreadable
                self.lastErrorMessage = "无法读取现有记忆，已停止写入以保护原文件。"
            }
            await self.events.hydrateAsyncIfNeeded()
            await self.health.hydrateAsyncIfNeeded()
        }
    }

    func awaitHydrationIfNeeded() async {
        if loadState == .notLoaded, hydrationTask == nil {
            startAsyncHydrationIfNeeded()
        }
        if let task = hydrationTask {
            await task.value
        }
    }

    func flushPendingWritesSync() {
        if let pending = pendingPersistedRecords {
            recordsSnapshotFile?.cancel()
            pendingPersistedRecords = nil
            do {
                try FileManager.default.createDirectory(
                    at: fileURL.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                let data = try encoder.encode(pending)
                try data.write(to: fileURL, options: [.atomic])
            } catch {
                print("[IOSMemoryPersistence] flush failed: \(error.localizedDescription)")
            }
        }
        if let pendingProfile = pendingProfileWrite {
            profileSnapshotFile?.cancel()
            pendingProfileWrite = nil
            hasPendingProfileDelete = false
            do {
                try FileManager.default.createDirectory(
                    at: profileURL.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                try encoder.encode(pendingProfile).write(to: profileURL, options: [.atomic])
            } catch {
                print("[IOSMemoryPersistence] profile flush failed: \(error.localizedDescription)")
            }
        } else if hasPendingProfileDelete {
            profileSnapshotFile?.cancel()
            hasPendingProfileDelete = false
            if FileManager.default.fileExists(atPath: profileURL.path) {
                try? FileManager.default.removeItem(at: profileURL)
            }
        }
        events.flushPendingWritesSync()
        health.flushPendingWritesSync()
    }

    func flush() async {
        if let task = recordsSnapshotFile?.pending {
            await task.value
        }
        if let task = profileSnapshotFile?.pending {
            await task.value
        }
        await events.flush()
        await health.flush()
    }

    private func scheduleMarkdownSync(records: [MemoryRecord], profile: IOSMemoryProfile?) {
        if !asyncDebouncedWrites {
            markdownStore.syncIfChanged(records: records, profile: profile)
            return
        }
        markdownSyncTask?.cancel()
        markdownSyncTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard let self, !Task.isCancelled else { return }
            self.markdownStore.syncIfChanged(records: self.records, profile: self.profile)
        }
    }

    private static func materializePersistedRecords(
        _ persisted: [PersistedMemoryRecord]
    ) throws -> ([MemoryRecord], [Int32: IOSMemorySyncMeta], [IOSMemoryTombstone]) {
        var liveRecords: [MemoryRecord] = []
        var loadedMeta: [Int32: IOSMemorySyncMeta] = [:]
        var loadedTombstones: [IOSMemoryTombstone] = []
        for item in persisted {
            if item.deleted == true {
                guard Int32(exactly: item.id) != nil else {
                    throw DecodingError.dataCorrupted(.init(
                        codingPath: [],
                        debugDescription: "Memory id is outside the 32-bit signed integer range"
                    ))
                }
                loadedTombstones.append(
                    IOSMemoryTombstone(
                        id: item.id,
                        uid: item.uid ?? "",
                        scope: item.scope,
                        kind: item.kind,
                        assistantId: item.assistantId,
                        syncedRev: item.syncedRev ?? 0,
                        dirty: item.dirty ?? false,
                        localOnly: item.localOnly ?? false,
                        updatedAt: item.updatedAt,
                        deletedConfirmedAtMs: item.deletedConfirmedAtMs
                    )
                )
            } else {
                let kmp = try item.toKmp()
                liveRecords.append(kmp)
                loadedMeta[kmp.id] = IOSMemorySyncMeta(
                    uploadAttempted: item.uploadAttempted ?? false,
                    rejected: item.rejected ?? false,
                    uid: item.uid ?? "",
                    syncedRev: item.syncedRev ?? 0,
                    dirty: item.dirty ?? false,
                    localOnly: item.localOnly ?? false
                )
            }
        }
        return (liveRecords, loadedMeta, loadedTombstones)
    }

    /// Load persisted records into the KMP store. Call once at app startup.
    /// A missing file starts an empty library. An unreadable file is preserved
    /// and blocks later writes until a subsequent load succeeds.
    func load() {
        flushPendingWritesSync()
        hydrationTask?.cancel()
        hydrationTask = nil
        needsSyncPreparation = true
        profile = (try? Data(contentsOf: profileURL)).flatMap { try? decoder.decode(IOSMemoryProfile.self, from: $0) }
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            IosMemoryFactory.shared.replaceAll(records: [])
            syncMetaById = [:]
            tombstones = []
            loadState = .missing
            lastErrorMessage = nil
            refresh()
            // An externally deleted store also retires its derived documents.
            markdownStore.syncIfChanged(records: [], profile: profile)
            return
        }
        do {
            let data = try Data(contentsOf: fileURL)
            let persisted = try decoder.decode([PersistedMemoryRecord].self, from: data)
            let (liveRecords, loadedMeta, loadedTombstones) = try Self.materializePersistedRecords(persisted)
            IosMemoryFactory.shared.replaceAll(records: liveRecords)
            syncMetaById = loadedMeta
            tombstones = loadedTombstones
            records = liveRecords
            revision += 1
            loadState = .loaded
            lastErrorMessage = nil
            markdownStore.syncIfChanged(records: liveRecords, profile: profile)
        } catch {
            loadState = .unreadable
            lastErrorMessage = "无法读取现有记忆，已停止写入以保护原文件。"
        }
    }

    func refresh() {
        records = IosMemoryFactory.shared.getAllRecords()
        revision += 1
    }

    /// Derived Markdown documents (index.md + topics/) for the overview list.
    /// Read after every persist — regeneration is signature-gated so the list
    /// always mirrors the latest store snapshot.
    func memoryDocuments() -> [IOSMemoryMarkdownDocument] {
        markdownStore.listDocuments()
    }

    /// Document text for display — generated `<!-- -->` marker lines are
    /// stripped since the Markdown renderer shows them as literal text.
    func memoryDocumentText(relativePath: String) -> String? {
        markdownStore.readDocument(relativePath: relativePath)?
            .split(separator: "\n", omittingEmptySubsequences: false)
            .filter { !$0.hasPrefix("<!--") }
            .joined(separator: "\n")
    }

    func refreshWikiDocuments() {
        markdownStore.syncIfChanged(records: records, profile: profile)
        revision += 1
    }

    func syncMeta(for id: Int32) -> IOSMemorySyncMeta? {
        syncMetaById[id]
    }

    func isLocalOnly(id: Int32) -> Bool {
        syncMetaById[id]?.localOnly ?? false
    }

    @discardableResult
    func setLocalOnly(_ localOnly: Bool, for id: Int32) -> Bool {
        guard records.contains(where: { $0.id == id }) else { return false }
        return persist(previousRecords: records, localOnlyChange: (id, localOnly))
    }

    static func isSyncEligibleRecord(_ record: MemoryRecord, localOnly: Bool) -> Bool {
        guard !localOnly else { return false }
        let globalBucket = (record.scope == .core && record.assistantId == IosMemoryFactory.shared.GLOBAL_MEMORY_ID)
            || (record.scope == .longTerm && record.assistantId == IosMemoryFactory.shared.LONG_TERM_MEMORY_ID)
        return (globalBucket || record.isBotMemory) && isShareable(scope: record.scope, kind: record.kind, content: record.content)
    }

    fileprivate static func isShareable(scope: MemoryScope, kind: MemoryKind, content: String) -> Bool {
        (scope == .core || scope == .longTerm) && kind != .topic && !isSensitiveMemoryContent(content)
    }

    // Sever the old cloud identity; its eventual delete acknowledgement must never remove the private copy.
    private static func withdrawCloudCopyIfNeeded(
        _ record: MemoryRecord, meta: inout IOSMemorySyncMeta, tombstones: inout [IOSMemoryTombstone]
    ) -> Bool {
        guard !isSyncEligibleRecord(record, localOnly: meta.localOnly), !meta.uid.isEmpty,
              meta.syncedRev > 0 || meta.uploadAttempted else { return false }
        tombstones.append(IOSMemoryTombstone(
            id: Int(record.id), uid: meta.uid, scope: record.scope.wireName, kind: record.kind.wireName,
            assistantId: record.assistantId, syncedRev: meta.syncedRev, dirty: true, localOnly: false,
            updatedAt: record.updatedAt, deletedConfirmedAtMs: nil
        ))
        meta = IOSMemorySyncMeta(uid: UUID().uuidString.lowercased(), syncedRev: 0, dirty: false, localOnly: meta.localOnly)
        return true
    }

    private static func syncFieldsDiffer(_ lhs: MemoryRecord, _ rhs: MemoryRecord) -> Bool {
        lhs.content != rhs.content
            || lhs.assistantId != rhs.assistantId
            || lhs.scope.wireName != rhs.scope.wireName
            || lhs.kind.wireName != rhs.kind.wireName
            || lhs.pinned != rhs.pinned
            || lhs.archived != rhs.archived
            || lhs.expiresAt?.int64Value != rhs.expiresAt?.int64Value
            || abs(lhs.confidence - rhs.confidence) > 0.0001
    }

    /// Write the current KMP records to disk. Call after each local mutation.
    @discardableResult
    func persist(previousRecords: [MemoryRecord], localOnlyChange: (id: Int32, value: Bool)? = nil, immediate: Bool = false) -> Bool {
        guard loadState != .notLoaded else {
            lastErrorMessage = "记忆尚未加载，无法安全写入。"
            rollback(to: previousRecords)
            return false
        }
        guard loadState != .unreadable else {
            rollback(to: previousRecords)
            return false
        }
        let snapshot = IosMemoryFactory.shared.snapshotRecords()
        let previousById = Dictionary(uniqueKeysWithValues: previousRecords.map { ($0.id, $0) })
        let snapshotById = Dictionary(uniqueKeysWithValues: snapshot.map { ($0.id, $0) })
        let previousMeta = syncMetaById
        let previousTombstones = tombstones
        var nextMeta = syncMetaById
        var nextTombstones = tombstones
        var hasSyncableLocalMutation = false
        let nowMs = Int64(Date().timeIntervalSince1970 * 1_000)

        for record in snapshot {
            if let old = previousById[record.id] {
                var meta = nextMeta[record.id] ?? IOSMemorySyncMeta(uid: "", syncedRev: 0, dirty: false, localOnly: false)
                let oldLocalOnly = meta.localOnly
                if let localOnlyChange, localOnlyChange.id == record.id { meta.localOnly = localOnlyChange.value }
                if meta.localOnly != oldLocalOnly || Self.syncFieldsDiffer(old, record) {
                    meta.rejected = false
                    if Self.withdrawCloudCopyIfNeeded(record, meta: &meta, tombstones: &nextTombstones) {
                        hasSyncableLocalMutation = true
                    }
                    if meta.uid.isEmpty { meta.uid = UUID().uuidString.lowercased() }
                    meta.dirty = Self.isSyncEligibleRecord(record, localOnly: meta.localOnly)
                    if meta.dirty { hasSyncableLocalMutation = true }
                }
                nextMeta[record.id] = meta
            } else {
                var meta = nextMeta[record.id] ?? IOSMemorySyncMeta(
                    uid: UUID().uuidString.lowercased(),
                    syncedRev: 0,
                    dirty: false,
                    localOnly: false
                )
                if meta.uid.isEmpty { meta.uid = UUID().uuidString.lowercased() }
                if let localOnlyChange, localOnlyChange.id == record.id { meta.localOnly = localOnlyChange.value }
                meta.dirty = Self.isSyncEligibleRecord(record, localOnly: meta.localOnly)
                if meta.dirty { hasSyncableLocalMutation = true }
                nextMeta[record.id] = meta
                nextTombstones.removeAll { $0.uid == meta.uid }
            }
        }

        // Convert hard-deleted records into tombstones (C-MEM-V1).
        for old in previousRecords where snapshotById[old.id] == nil {
            let meta = nextMeta.removeValue(forKey: old.id)
            let localOnly = meta?.localOnly ?? false
            let syncedRev = meta?.syncedRev ?? 0
            let uid = (meta?.uid.isEmpty == false) ? meta!.uid : UUID().uuidString.lowercased()
            let dirty = syncedRev > 0 || meta?.uploadAttempted == true
            if dirty || Self.isSyncEligibleRecord(old, localOnly: localOnly) {
                nextTombstones.removeAll { $0.uid == uid }
                if dirty { hasSyncableLocalMutation = true }
                nextTombstones.append(
                    IOSMemoryTombstone(
                        id: Int(old.id),
                        uid: uid,
                        scope: old.scope.wireName,
                        kind: old.kind.wireName,
                        assistantId: old.assistantId,
                        syncedRev: syncedRev,
                        dirty: dirty,
                        localOnly: false,
                        updatedAt: max(nowMs, old.updatedAt),
                        deletedConfirmedAtMs: dirty ? nil : nowMs
                    )
                )
            }
        }

        do {
            try writeRecordsToDisk(snapshot, metaById: nextMeta, tombstones: nextTombstones, allowsDebounce: !immediate)
            syncMetaById = nextMeta
            tombstones = nextTombstones
            records = snapshot
            revision += 1
            loadState = .loaded
            lastErrorMessage = nil
            // A stale profile may still describe deleted or superseded facts;
            // drop it now instead of keeping that text until the next pass.
            if let profile,
               profile.coveredRecords(in: snapshot, now: nowMs) == nil {
                saveProfile(nil)
            }
            scheduleMarkdownSync(records: snapshot, profile: profile)
            if hasSyncableLocalMutation {
                onLocalSyncableMutation?()
            }
            return true
        } catch {
            print("[IOSMemoryPersistence] persist failed: \(error.localizedDescription)")
            lastErrorMessage = "无法写入记忆，请检查设备存储空间后重试。"
            syncMetaById = previousMeta
            tombstones = previousTombstones
            rollback(to: previousRecords)
            return false
        }
    }

    private func writeRecordsToDisk(
        _ snapshot: [MemoryRecord],
        metaById: [Int32: IOSMemorySyncMeta],
        tombstones: [IOSMemoryTombstone],
        allowsDebounce: Bool = false
    ) throws {
        var persisted = snapshot.map { record -> PersistedMemoryRecord in
            let meta = metaById[record.id]
            return PersistedMemoryRecord.from(record, meta: meta)
        }
        persisted.append(contentsOf: tombstones.map { PersistedMemoryRecord.fromTombstone($0) })
        if allowsDebounce, let recordsSnapshotFile {
            pendingPersistedRecords = persisted
            let payload = persisted
            recordsSnapshotFile.schedule(encode: {
                try JSONEncoder().encode(payload)
            }, didWrite: { [weak self] _ in
                self?.pendingPersistedRecords = nil
            })
            return
        }
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let data = try encoder.encode(persisted)
        try data.write(to: fileURL, options: [.atomic])
        // Cloud sync can now send these records or advance its cursor. A queued local
        // snapshot from before this commit must never replace the committed state.
        recordsSnapshotFile?.cancel()
        pendingPersistedRecords = nil
    }

    // MARK: - C-MEM-V1 Sync Storage Helpers (Invariant I2: fromSync never sets dirty or emits onLocalSyncableMutation)

    @discardableResult
    func prepareLegacyRecordsForSync() throws -> Bool {
        guard needsSyncPreparation, loadState == .loaded || loadState == .missing else { return false }
        let snapshot = IosMemoryFactory.shared.snapshotRecords()
        var nextMeta = syncMetaById
        var nextTombstones = tombstones
        var changed = false
        for record in snapshot {
            var meta = nextMeta[record.id] ?? IOSMemorySyncMeta(uid: "", syncedRev: 0, dirty: false, localOnly: false)
            if Self.withdrawCloudCopyIfNeeded(record, meta: &meta, tombstones: &nextTombstones) {
                nextMeta[record.id] = meta
                changed = true
            } else if meta.uid.isEmpty, Self.isSyncEligibleRecord(record, localOnly: meta.localOnly) {
                meta.uid = UUID().uuidString.lowercased()
                meta.dirty = true
                nextMeta[record.id] = meta
                changed = true
            }
        }
        guard changed else {
            needsSyncPreparation = false
            return false
        }
        try writeRecordsToDisk(snapshot, metaById: nextMeta, tombstones: nextTombstones)
        syncMetaById = nextMeta
        tombstones = nextTombstones
        loadState = .loaded
        needsSyncPreparation = false
        return true
    }

    func markUploadsAttempted(_ sent: [String: PendingSyncRecord]) throws {
        var nextMeta = syncMetaById
        var changed = false
        for item in sent.values where !item.isDelete && item.baseRev == 0 {
            guard var meta = nextMeta[item.localId], meta.uid == item.uid, !meta.uploadAttempted else { continue }
            meta.uploadAttempted = true
            nextMeta[item.localId] = meta
            changed = true
        }
        guard changed else { return }
        try writeRecordsToDisk(records, metaById: nextMeta, tombstones: tombstones)
        syncMetaById = nextMeta
    }

    struct PendingSyncRecord {
        let localId: Int32
        let uid: String
        let baseRev: Int64
        let isDelete: Bool
        let record: MemoryRecord?
        let updatedAtMs: Int64
    }

    func dirtySyncRecords(includeBots: Bool = true) -> [PendingSyncRecord] {
        let snapshot = IosMemoryFactory.shared.snapshotRecords()
        var pending: [PendingSyncRecord] = []
        for record in snapshot {
            guard includeBots || !record.isBotMemory, let meta = syncMetaById[record.id],
                  meta.dirty,
                  !meta.uid.isEmpty,
                  Self.isSyncEligibleRecord(record, localOnly: meta.localOnly)
            else { continue }
            pending.append(
                PendingSyncRecord(
                    localId: record.id,
                    uid: meta.uid,
                    baseRev: meta.syncedRev,
                    isDelete: false,
                    record: record,
                    updatedAtMs: record.updatedAt
                )
            )
        }
        for tomb in tombstones where (includeBots || !tomb.assistantId.hasPrefix("bot:")) && tomb.dirty && !tomb.localOnly && !tomb.uid.isEmpty {
            pending.append(
                PendingSyncRecord(
                    localId: Int32(tomb.id),
                    uid: tomb.uid,
                    baseRev: tomb.syncedRev,
                    isDelete: true,
                    record: nil,
                    updatedAtMs: tomb.updatedAt
                )
            )
        }
        return pending
    }

    func applySyncBatchResults(
        _ results: [IOSCloudMemoryBatchOpResult],
        sentByOpId: [String: PendingSyncRecord],
        nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1_000)
    ) throws {
        guard loadState == .loaded || loadState == .missing else { throw CocoaError(.fileReadCorruptFile) }
        var live = IosMemoryFactory.shared.snapshotRecords()
        var nextMeta = syncMetaById
        var nextTombstones = tombstones
        var changed = false

        for res in results {
            guard let sent = sentByOpId[res.opId], res.uid == sent.uid else { continue }
            if let current = res.current, let record = sent.record, current.agentId != record.syncAgentId {
                throw URLError(.cannotParseResponse)
            }
            let matchingLive = live.first { $0.id == sent.localId && nextMeta[$0.id]?.uid == sent.uid }
            let unchangedLive = matchingLive.flatMap { current in
                sent.record.map { !Self.syncFieldsDiffer(current, $0) && current.updatedAt == sent.updatedAtMs }
            } ?? false
            switch res.status {
            case "applied", "unchanged":
                if sent.isDelete {
                    if let idx = nextTombstones.firstIndex(where: { $0.uid == sent.uid }) {
                        if nextTombstones[idx].updatedAt == sent.updatedAtMs {
                            nextTombstones[idx].syncedRev = max(nextTombstones[idx].syncedRev, res.rev)
                            nextTombstones[idx].dirty = false
                            nextTombstones[idx].deletedConfirmedAtMs = nowMs
                            changed = true
                        }
                    }
                } else if matchingLive != nil, var meta = nextMeta[sent.localId] {
                    meta.syncedRev = max(meta.syncedRev, res.rev)
                    if unchangedLive {
                        meta.rejected = false
                        meta.dirty = false
                        // The pull cursor may skip this revision after the write acknowledgement.
                        if let current = res.current, current.uid == sent.uid, !current.deleted,
                           let index = live.firstIndex(where: { $0.id == sent.localId }),
                           live[index].originDeviceId != nil && current.originDeviceId == localSyncDeviceId {
                            live[index] = updatedRecord(live[index], from: current)
                        }
                    }
                    nextMeta[sent.localId] = meta
                    changed = true
                }

            case "duplicate":
                let canonicalUid = (res.canonicalUid?.isEmpty == false) ? res.canonicalUid! : sent.uid
                // A newer edit keeps its original UID and will be retried as a separate fact.
                guard unchangedLive else { continue }
                if let recIdx = live.firstIndex(where: { $0.id == sent.localId }) {
                    let existingCanonicalId = nextMeta.first(where: { $0.key != sent.localId && $0.value.uid == canonicalUid })?.key
                    if let existingId = existingCanonicalId,
                       let existingIdx = live.firstIndex(where: { $0.id == existingId })
                    {
                        if var targetMeta = nextMeta[existingId], !targetMeta.dirty {
                            if let current = res.current {
                                live[existingIdx] = updatedRecord(live[existingIdx], from: current)
                                targetMeta.rejected = false
                            }
                            targetMeta.syncedRev = max(targetMeta.syncedRev, res.rev)
                            nextMeta[existingId] = targetMeta
                        }
                        live.remove(at: recIdx)
                        nextMeta.removeValue(forKey: sent.localId)
                    } else {
                        if let current = res.current {
                            live[recIdx] = updatedRecord(live[recIdx], from: current)
                        }
                        var meta = nextMeta[sent.localId] ?? IOSMemorySyncMeta(uid: canonicalUid, syncedRev: 0, dirty: false, localOnly: false)
                        meta.uid = canonicalUid
                        meta.syncedRev = max(meta.syncedRev, res.rev)
                        meta.rejected = false
                        meta.dirty = false
                        nextMeta[sent.localId] = meta
                    }
                    changed = true
                }

            case "conflict":
                if let current = res.current, current.deleted || unchangedLive {
                    applySingleRemoteFromSync(current, live: &live, metaById: &nextMeta, tombstones: &nextTombstones,
                                              nowMs: nowMs, resolvingConflict: true)
                    changed = true
                }

            case "rejected":
                if sent.isDelete {
                    if let idx = nextTombstones.firstIndex(where: { $0.uid == sent.uid }) {
                        nextTombstones[idx].dirty = false
                        changed = true
                    }
                } else if unchangedLive, var meta = nextMeta[sent.localId] {
                    meta.dirty = false
                    meta.rejected = true
                    nextMeta[sent.localId] = meta
                    changed = true
                }

            default:
                break
            }
        }

        guard changed else { return }
        try commitFromSync(live: live, metaById: nextMeta, tombstones: nextTombstones)
    }

    func applyRemoteSyncChanges(
        _ items: [IOSCloudSyncMemory],
        nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1_000)
    ) throws {
        guard loadState == .loaded || loadState == .missing else { throw CocoaError(.fileReadCorruptFile) }
        guard !items.isEmpty else { return }
        var live = IosMemoryFactory.shared.snapshotRecords()
        var nextMeta = syncMetaById
        var nextTombstones = tombstones
        for item in items {
            applySingleRemoteFromSync(item, live: &live, metaById: &nextMeta, tombstones: &nextTombstones, nowMs: nowMs)
        }
        try commitFromSync(live: live, metaById: nextMeta, tombstones: nextTombstones)
    }

    func markUnsyncedRecordsDirtyAfterReset(knownCloudUids: Set<String>) throws {
        guard loadState == .loaded || loadState == .missing else { throw CocoaError(.fileReadCorruptFile) }
        let live = IosMemoryFactory.shared.snapshotRecords()
        var nextMeta = syncMetaById
        var changed = false
        for record in live {
            var meta = nextMeta[record.id] ?? IOSMemorySyncMeta(uid: "", syncedRev: 0, dirty: false, localOnly: false)
            guard Self.isSyncEligibleRecord(record, localOnly: meta.localOnly) else { continue }
            if meta.uid.isEmpty {
                meta.uid = UUID().uuidString.lowercased()
            }
            if !knownCloudUids.contains(meta.uid) {
                // A known revision lets the server enforce a deletion even after its tombstone was pruned.
                meta.dirty = true
                nextMeta[record.id] = meta
                changed = true
            }
        }
        guard changed else { return }
        try commitFromSync(live: live, metaById: nextMeta, tombstones: tombstones)
    }

    @discardableResult
    func purgeExpiredTombstones(nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1_000)) throws -> Int {
        guard loadState == .loaded || loadState == .missing else { return 0 }
        let retentionMs: Int64 = 30 * 24 * 60 * 60 * 1_000
        let cutoff = nowMs - retentionMs
        let kept = tombstones.filter { tomb in
            guard !tomb.dirty, let confirmedAt = tomb.deletedConfirmedAtMs else { return true }
            return confirmedAt > cutoff
        }
        let removed = tombstones.count - kept.count
        guard removed > 0 else { return 0 }
        try commitFromSync(live: IosMemoryFactory.shared.snapshotRecords(), metaById: syncMetaById, tombstones: kept)
        return removed
    }

    private func commitFromSync(
        live: [MemoryRecord],
        metaById: [Int32: IOSMemorySyncMeta],
        tombstones: [IOSMemoryTombstone]
    ) throws {
        do {
            try writeRecordsToDisk(live, metaById: metaById, tombstones: tombstones)
            IosMemoryFactory.shared.replaceAll(records: live)
            syncMetaById = metaById
            self.tombstones = tombstones
            records = live
            revision += 1
            loadState = .loaded
            lastErrorMessage = nil
            markdownStore.syncIfChanged(records: live, profile: profile)
        } catch {
            lastErrorMessage = "无法写入记忆，请检查设备存储空间后重试。"
            throw error
        }
    }

    private func applySingleRemoteFromSync(
        _ item: IOSCloudSyncMemory,
        live: inout [MemoryRecord],
        metaById: inout [Int32: IOSMemorySyncMeta],
        tombstones: inout [IOSMemoryTombstone],
        nowMs: Int64,
        resolvingConflict: Bool = false
    ) {
        guard !item.uid.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, item.rev > 0,
              item.agentId == "global" || (item.agentId.hasPrefix("bot:") && item.agentId.count > 4) else { return }
        let matchingId = metaById.first(where: { $0.value.uid == item.uid })?.key

        if let matchingId {
            guard let meta = metaById[matchingId], !meta.localOnly, meta.syncedRev <= item.rev,
                  let row = live.first(where: { $0.id == matchingId }), row.syncAgentId == item.agentId else { return }
        }
        if item.deleted {
            if let existingId = matchingId,
               let liveIdx = live.firstIndex(where: { $0.id == existingId })
            {
                let old = live.remove(at: liveIdx)
                let oldMeta = metaById.removeValue(forKey: existingId)
                tombstones.removeAll { $0.uid == item.uid }
                tombstones.append(
                    IOSMemoryTombstone(
                        id: Int(existingId),
                        uid: item.uid,
                        scope: old.scope.wireName,
                        kind: old.kind.wireName,
                        assistantId: old.assistantId,
                        syncedRev: max(oldMeta?.syncedRev ?? 0, item.rev),
                        dirty: false,
                        localOnly: false,
                        updatedAt: max(old.updatedAt, item.updatedAtMs),
                        deletedConfirmedAtMs: nowMs
                    )
                )
            } else if let tombIdx = tombstones.firstIndex(where: { $0.uid == item.uid }) {
                tombstones[tombIdx].syncedRev = max(tombstones[tombIdx].syncedRev, item.rev)
                tombstones[tombIdx].dirty = false
                tombstones[tombIdx].deletedConfirmedAtMs = tombstones[tombIdx].deletedConfirmedAtMs ?? nowMs
            } else {
                let id = max(Int(live.map(\.id).max() ?? 999), tombstones.map(\.id).max() ?? 999) + 1
                tombstones.append(IOSMemoryTombstone(id: id, uid: item.uid, scope: item.scope, kind: item.kind,
                    assistantId: item.agentId, syncedRev: item.rev, dirty: false, localOnly: false,
                    updatedAt: item.updatedAtMs, deletedConfirmedAtMs: nowMs))
            }
            return
        }

        guard let scope = memoryScopeByName(item.scope), let kind = memoryKindByName(item.kind),
              !item.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              Self.isShareable(scope: scope, kind: kind, content: item.content) else { return }

        if let existingId = matchingId,
           let liveIdx = live.firstIndex(where: { $0.id == existingId })
        {
            // A legacy cursor can already cover the content before the server supplied attribution.
            guard let currentMeta = metaById[existingId], item.rev >= currentMeta.syncedRev,
                  item.rev > currentMeta.syncedRev || (live[liveIdx].originDeviceId == nil && !item.originDeviceId.isEmpty
                    && item.originDeviceId != localSyncDeviceId),
                  !currentMeta.dirty || resolvingConflict else { return }
            live[liveIdx] = updatedRecord(live[liveIdx], from: item)
            var meta = metaById[existingId] ?? IOSMemorySyncMeta(uid: item.uid, syncedRev: 0, dirty: false, localOnly: false)
            meta.syncedRev = max(meta.syncedRev, item.rev)
            meta.rejected = false
            meta.dirty = false
            metaById[existingId] = meta
            return
        }

        // Local pending delete wins; wait for push instead of resurrecting.
        if let tomb = tombstones.first(where: { $0.uid == item.uid }), tomb.dirty || item.rev <= tomb.syncedRev {
            return
        }
        tombstones.removeAll { $0.uid == item.uid }

        let maxLiveId = live.map(\.id).max() ?? 999
        let maxTombId = tombstones.map { Int32(clamping: $0.id) }.max() ?? 999
        let nextId = max(max(maxLiveId, maxTombId), 999) + 1
        let assistantId = item.agentId != "global" ? item.agentId : (scope == .core) ? IosMemoryFactory.shared.GLOBAL_MEMORY_ID : IosMemoryFactory.shared.LONG_TERM_MEMORY_ID
        let createdAt = item.createdAtMs > 0 ? item.createdAtMs : nowMs
        let updatedAt = item.updatedAtMs > 0 ? item.updatedAtMs : createdAt

        let created = MemoryRecord(
            id: nextId,
            content: item.content,
            scope: scope,
            kind: kind,
            assistantId: assistantId,
            sourceConversationId: nil,
            sourceMessageIds: [],
            supersedesIds: [],
            expiresAt: item.expiresAt.map { KotlinLong(value: $0) },
            confidence: Float(item.confidence),
            pinned: item.pinned,
            archived: item.archived,
            createdAt: createdAt,
            updatedAt: updatedAt,
            lastUsedAt: nil,
            topicTitle: nil,
            memberIds: [],
            lastReinforcedAt: nil,
            originDeviceId: item.originDeviceId == localSyncDeviceId ? nil : item.originDeviceId,
            originDeviceName: item.originDeviceId == localSyncDeviceId ? nil : item.originDeviceName
        )
        live.append(created)
        metaById[nextId] = IOSMemorySyncMeta(
            uid: item.uid,
            syncedRev: item.rev,
            dirty: false,
            localOnly: false
        )
    }

    private func updatedRecord(_ existing: MemoryRecord, from remote: IOSCloudSyncMemory) -> MemoryRecord {
        let scope = memoryScopeByName(remote.scope) ?? existing.scope
        let kind = memoryKindByName(remote.kind) ?? existing.kind
        let assistantId = (existing.isBotMemory || scope == existing.scope)
            ? existing.assistantId
            : ((scope == .core) ? IosMemoryFactory.shared.GLOBAL_MEMORY_ID : IosMemoryFactory.shared.LONG_TERM_MEMORY_ID)
        return MemoryRecord(
            id: existing.id,
            content: remote.content,
            scope: scope,
            kind: kind,
            assistantId: assistantId,
            sourceConversationId: existing.sourceConversationId,
            sourceMessageIds: existing.sourceMessageIds,
            supersedesIds: existing.supersedesIds,
            expiresAt: remote.expiresAt.map { KotlinLong(value: $0) },
            confidence: Float(remote.confidence),
            pinned: remote.pinned,
            archived: remote.archived,
            createdAt: existing.createdAt,
            updatedAt: max(remote.updatedAtMs, existing.createdAt),
            lastUsedAt: existing.lastUsedAt,
            topicTitle: existing.topicTitle,
            memberIds: existing.memberIds,
            lastReinforcedAt: existing.lastReinforcedAt,
            originDeviceId: remote.originDeviceId == localSyncDeviceId ? nil : remote.originDeviceId,
            originDeviceName: remote.originDeviceId == localSyncDeviceId ? nil : remote.originDeviceName
        )
    }

    private var profileURL: URL {
        fileURL.deletingLastPathComponent().appendingPathComponent("profile.json", isDirectory: false)
    }

    /// Replace (or with nil, remove) the derived profile. Requires a usable
    /// store, like `persist`; returns false without changing state on failure.
    @discardableResult
    func saveProfile(_ newProfile: IOSMemoryProfile?) -> Bool {
        guard loadState == .loaded || loadState == .missing else { return false }
        if asyncDebouncedWrites, let profileSnapshotFile {
            if let newProfile {
                pendingProfileWrite = newProfile
                hasPendingProfileDelete = false
                profileSnapshotFile.schedule(encode: {
                    try JSONEncoder().encode(newProfile)
                }, didWrite: { [weak self] _ in
                    self?.pendingProfileWrite = nil
                })
            } else {
                profileSnapshotFile.cancel()
                pendingProfileWrite = nil
                hasPendingProfileDelete = true
                let url = profileURL
                Task.detached(priority: .utility) { [weak self] in
                    if FileManager.default.fileExists(atPath: url.path) {
                        try? FileManager.default.removeItem(at: url)
                    }
                    await MainActor.run {
                        self?.hasPendingProfileDelete = false
                    }
                }
            }
            profile = newProfile
            revision += 1
            scheduleMarkdownSync(records: records, profile: newProfile)
            return true
        }
        do {
            if let newProfile {
                try FileManager.default.createDirectory(
                    at: profileURL.deletingLastPathComponent(), withIntermediateDirectories: true
                )
                try encoder.encode(newProfile).write(to: profileURL, options: [.atomic])
            } else if FileManager.default.fileExists(atPath: profileURL.path) {
                try FileManager.default.removeItem(at: profileURL)
            }
        } catch {
            print("[IOSMemoryPersistence] profile save failed: \(error.localizedDescription)")
            return false
        }
        profile = newProfile
        revision += 1
        markdownStore.syncIfChanged(records: records, profile: newProfile)
        return true
    }

    /// P2-b: 记忆召回使用记录（零模型依赖）。
    ///
    /// "Injected into upload = used" —— 只要这些记忆被召回注入本次上传即视为已
    /// 使用，不要求模型实际引用它们。只更新 `lastUsedAt`（不动 updatedAt/
    /// content），内存 StateFlow 同步 + 原子写盘。
    ///
    /// 同一 run 的去抖由 ChatConversationRunState 持有，本存储入口每次独立调用
    /// 都记录真实使用，不能把上一 run 的注入集合当作本轮去抖依据。
    ///
    /// - Parameter force: P2-c 修复 2。模型显式引用（citation flush）与召回标记
    ///   语义不同：引用是模型的显式信号，即使与上一 run 的召回集合完全一致也
    ///   必须生效。所有 force 调用方都是 citation flush，因此 force 同时记一次
    ///   强化（`lastReinforcedAt`），供短期 → 长期升级判断；存储本身不再去抖。
    /// - Returns: 本次调用是否发生了实际写盘。
    @discardableResult
    func markUsed(ids: Set<Int32>, now: Int64 = Int64(Date().timeIntervalSince1970 * 1_000), force: Bool = false, runId: String? = nil) -> Bool {
        guard !ids.isEmpty else { return false }
        let previousRecords = IosMemoryFactory.shared.snapshotRecords()
        let kotlinIds = ids.map { KotlinInt(value: $0) }
        if force {
            IosMemoryFactory.shared.reinforceMemories(ids: kotlinIds, timestamp: now)
        } else {
            IosMemoryFactory.shared.touchMemories(ids: kotlinIds, timestamp: now)
        }
        guard persist(previousRecords: previousRecords) else { return false }
        events.recordRecall(ids: ids, runId: runId, cited: force, now: now)
        return true
    }

    private func rollback(to previousRecords: [MemoryRecord]) {
        IosMemoryFactory.shared.replaceAll(records: previousRecords)
        records = previousRecords
        revision += 1
    }
}

// MARK: - Codable mirror of KMP MemoryRecord

/// Swift Codable mirror of KMP `MemoryRecord`. Field names match the KMP
/// @Serializable defaults (camelCase) so the file is readable and round-trips
/// through kotlinx.serialization if ever consumed by KMP.
private struct PersistedMemoryRecord: Codable {
    var id: Int
    var content: String
    var scope: String
    var kind: String
    var assistantId: String
    var sourceConversationId: String?
    var sourceMessageIds: [String]
    var supersedesIds: [Int]
    var expiresAt: Int64?
    var confidence: Double
    var pinned: Bool
    var archived: Bool
    var createdAt: Int64
    var updatedAt: Int64
    var lastUsedAt: Int64?
    var topicTitle: String?
    var memberIds: [Int]
    var lastReinforcedAt: Int64?
    var originDeviceId: String?
    var originDeviceName: String?
    // C-MEM-V1 sync fields (optional on decode for lossless legacy migration).
    var uid: String?
    var syncedRev: Int64?
    var uploadAttempted: Bool?
    var rejected: Bool?
    var dirty: Bool?
    var localOnly: Bool?
    var deleted: Bool?
    var deletedConfirmedAtMs: Int64?

    init(
        id: Int,
        content: String,
        scope: String,
        kind: String,
        assistantId: String,
        sourceConversationId: String?,
        sourceMessageIds: [String],
        supersedesIds: [Int],
        expiresAt: Int64?,
        confidence: Double,
        pinned: Bool,
        archived: Bool,
        createdAt: Int64,
        updatedAt: Int64,
        lastUsedAt: Int64?,
        topicTitle: String?,
        memberIds: [Int],
        lastReinforcedAt: Int64?,
        originDeviceId: String? = nil,
        originDeviceName: String? = nil,
        uid: String? = nil,
        syncedRev: Int64? = nil,
        uploadAttempted: Bool? = nil,
        rejected: Bool? = nil,
        dirty: Bool? = nil,
        localOnly: Bool? = nil,
        deleted: Bool? = nil,
        deletedConfirmedAtMs: Int64? = nil
    ) {
        self.id = id
        self.content = content
        self.scope = scope
        self.kind = kind
        self.assistantId = assistantId
        self.sourceConversationId = sourceConversationId
        self.sourceMessageIds = sourceMessageIds
        self.supersedesIds = supersedesIds
        self.expiresAt = expiresAt
        self.confidence = confidence
        self.pinned = pinned
        self.archived = archived
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.lastUsedAt = lastUsedAt
        self.topicTitle = topicTitle
        self.memberIds = memberIds
        self.lastReinforcedAt = lastReinforcedAt
        self.originDeviceId = originDeviceId
        self.originDeviceName = originDeviceName
        self.uid = uid
        self.syncedRev = syncedRev
        self.uploadAttempted = uploadAttempted
        self.rejected = rejected
        self.dirty = dirty
        self.localOnly = localOnly
        self.deleted = deleted
        self.deletedConfirmedAtMs = deletedConfirmedAtMs
    }

    private enum CodingKeys: String, CodingKey {
        case originDeviceId, originDeviceName
        case id, content, scope, kind, assistantId, sourceConversationId, sourceMessageIds
        case supersedesIds, expiresAt, confidence, pinned, archived, createdAt, updatedAt, lastUsedAt
        case topicTitle, memberIds, lastReinforcedAt
        case uid, syncedRev, uploadAttempted, rejected, dirty, localOnly, deleted, deletedConfirmedAtMs
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(Int.self, forKey: .id)
        content = try c.decode(String.self, forKey: .content)
        scope = try c.decode(String.self, forKey: .scope)
        kind = try c.decode(String.self, forKey: .kind)
        assistantId = try c.decode(String.self, forKey: .assistantId)
        originDeviceId = try c.decodeIfPresent(String.self, forKey: .originDeviceId)
        originDeviceName = try c.decodeIfPresent(String.self, forKey: .originDeviceName)
        guard memoryScopeByName(scope) != nil else {
            throw DecodingError.dataCorruptedError(forKey: .scope, in: c, debugDescription: "Unknown memory scope")
        }
        guard memoryKindByName(kind) != nil else {
            throw DecodingError.dataCorruptedError(forKey: .kind, in: c, debugDescription: "Unknown memory kind")
        }
        sourceConversationId = try c.decodeIfPresent(String.self, forKey: .sourceConversationId)
        sourceMessageIds = try c.decodeIfPresent([String].self, forKey: .sourceMessageIds) ?? []
        supersedesIds = try c.decodeIfPresent([Int].self, forKey: .supersedesIds) ?? []
        expiresAt = try c.decodeIfPresent(Int64.self, forKey: .expiresAt)
        confidence = try c.decodeIfPresent(Double.self, forKey: .confidence) ?? 1
        pinned = try c.decodeIfPresent(Bool.self, forKey: .pinned) ?? false
        archived = try c.decodeIfPresent(Bool.self, forKey: .archived) ?? false
        createdAt = try c.decodeIfPresent(Int64.self, forKey: .createdAt) ?? 0
        updatedAt = try c.decodeIfPresent(Int64.self, forKey: .updatedAt) ?? createdAt
        lastUsedAt = try c.decodeIfPresent(Int64.self, forKey: .lastUsedAt)
        topicTitle = try c.decodeIfPresent(String.self, forKey: .topicTitle)
        memberIds = try c.decodeIfPresent([Int].self, forKey: .memberIds) ?? []
        lastReinforcedAt = try c.decodeIfPresent(Int64.self, forKey: .lastReinforcedAt)
        uid = try c.decodeIfPresent(String.self, forKey: .uid)
        syncedRev = try c.decodeIfPresent(Int64.self, forKey: .syncedRev)
        uploadAttempted = try c.decodeIfPresent(Bool.self, forKey: .uploadAttempted)
        rejected = try c.decodeIfPresent(Bool.self, forKey: .rejected)
        dirty = try c.decodeIfPresent(Bool.self, forKey: .dirty)
        localOnly = try c.decodeIfPresent(Bool.self, forKey: .localOnly)
        deleted = try c.decodeIfPresent(Bool.self, forKey: .deleted)
        deletedConfirmedAtMs = try c.decodeIfPresent(Int64.self, forKey: .deletedConfirmedAtMs)
    }

    static func from(_ record: MemoryRecord, meta: IOSMemorySyncMeta? = nil) -> PersistedMemoryRecord {
        PersistedMemoryRecord(
            id: Int(record.id),
            content: record.content,
            // [Slice 6 review P1] Use wireName (the @SerialName form, e.g.
            // "core"/"short_term"/"user") so the JSON file is interchangeable
            // with Android/KMP's kotlinx.serialization — not the Kotlin
            // constant identifier ("CORE"/"USER").
            scope: record.scope.wireName,
            kind: record.kind.wireName,
            assistantId: record.assistantId,
            sourceConversationId: record.sourceConversationId,
            sourceMessageIds: record.sourceMessageIds,
            supersedesIds: record.supersedesIds.map { Int(truncating: $0) },
            expiresAt: record.expiresAt?.int64Value,
            confidence: Double(record.confidence),
            pinned: record.pinned,
            archived: record.archived,
            createdAt: record.createdAt,
            updatedAt: record.updatedAt,
            lastUsedAt: record.lastUsedAt?.int64Value,
            topicTitle: record.topicTitle,
            memberIds: record.memberIds.map { Int(truncating: $0) },
            lastReinforcedAt: record.lastReinforcedAt?.int64Value,
            originDeviceId: record.originDeviceId,
            originDeviceName: record.originDeviceName,
            uid: meta?.uid.isEmpty == false ? meta?.uid : nil,
            syncedRev: meta?.syncedRev,
            uploadAttempted: meta?.uploadAttempted == true ? true : nil,
            rejected: meta?.rejected == true ? true : nil,
            dirty: meta?.dirty,
            localOnly: meta?.localOnly,
            deleted: false,
            deletedConfirmedAtMs: nil
        )
    }

    static func fromTombstone(_ tombstone: IOSMemoryTombstone) -> PersistedMemoryRecord {
        PersistedMemoryRecord(
            id: tombstone.id,
            content: "",
            scope: tombstone.scope,
            kind: tombstone.kind,
            assistantId: tombstone.assistantId,
            sourceConversationId: nil,
            sourceMessageIds: [],
            supersedesIds: [],
            expiresAt: nil,
            confidence: 1,
            pinned: false,
            archived: false,
            createdAt: tombstone.updatedAt,
            updatedAt: tombstone.updatedAt,
            lastUsedAt: nil,
            topicTitle: nil,
            memberIds: [],
            lastReinforcedAt: nil,
            uid: tombstone.uid,
            syncedRev: tombstone.syncedRev,
            dirty: tombstone.dirty,
            localOnly: tombstone.localOnly,
            deleted: true,
            deletedConfirmedAtMs: tombstone.deletedConfirmedAtMs
        )
    }

    func toKmp() throws -> MemoryRecord {
        guard let exactId = Int32(exactly: id) else {
            throw DecodingError.dataCorrupted(.init(
                codingPath: [],
                debugDescription: "Memory id is outside the 32-bit signed integer range"
            ))
        }
        let exactSupersedesIds = try supersedesIds.map { value -> KotlinInt in
            guard let exactValue = Int32(exactly: value) else {
                throw DecodingError.dataCorrupted(.init(
                    codingPath: [],
                    debugDescription: "Memory supersedesIds contains a value outside the 32-bit signed integer range"
                ))
            }
            return KotlinInt(value: exactValue)
        }
        let exactMemberIds = try memberIds.map { value -> KotlinInt in
            guard let exactValue = Int32(exactly: value) else {
                throw DecodingError.dataCorrupted(.init(
                    codingPath: [],
                    debugDescription: "Memory memberIds contains a value outside the 32-bit signed integer range"
                ))
            }
            return KotlinInt(value: exactValue)
        }
        let scopeValue = memoryScopeByName(scope) ?? MemoryScope.longTerm
        let kindValue = memoryKindByName(kind) ?? MemoryKind.note
        return MemoryRecord(
            id: exactId,
            content: content,
            scope: scopeValue,
            kind: kindValue,
            assistantId: assistantId,
            sourceConversationId: sourceConversationId,
            sourceMessageIds: sourceMessageIds,
            supersedesIds: exactSupersedesIds,
            expiresAt: expiresAt.map { KotlinLong(value: $0) },
            confidence: Float(confidence),
            pinned: pinned,
            archived: archived,
            createdAt: createdAt,
            updatedAt: updatedAt,
            lastUsedAt: lastUsedAt.map { KotlinLong(value: $0) },
            topicTitle: topicTitle,
            memberIds: exactMemberIds,
            lastReinforcedAt: lastReinforcedAt.map { KotlinLong(value: $0) },
            originDeviceId: originDeviceId,
            originDeviceName: originDeviceName
        )
    }
}

/// Iterate a KotlinArray<MemoryScope> by index (no Collection conformance in
/// the bridge) and match by `wireName` (the @SerialName form).
private func memoryScopeByName(_ wireName: String) -> MemoryScope? {
    let array = MemoryScope.values()
    let count = Int(array.size)
    for index in 0..<count {
        guard let value = array.get(index: Int32(index)) else { continue }
        if value.wireName == wireName { return value }
    }
    return nil
}

private func memoryKindByName(_ wireName: String) -> MemoryKind? {
    let array = MemoryKind.values()
    let count = Int(array.size)
    for index in 0..<count {
        guard let value = array.get(index: Int32(index)) else { continue }
        if value.wireName == wireName { return value }
    }
    return nil
}
