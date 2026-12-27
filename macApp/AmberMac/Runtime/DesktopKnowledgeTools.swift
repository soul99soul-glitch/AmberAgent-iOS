import CoreFoundation
import Foundation
@preconcurrency import GatewayCore

extension DesktopKnowledgeStore {
    // The tool runtime owns approval; mutation methods here publish only after a durable write.
    func executeTool(name: String, argumentsJSON: String, owner: UUID? = nil, isSpecialistBot: Bool = false,
                     controlConfirmed: Bool = false) throws -> String {
        if let loadError { throw DesktopRuntimeError.message(loadError) }
        guard let data = argumentsJSON.data(using: .utf8),
              let arguments = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw DesktopRuntimeError.message("工具参数须为 JSON 对象。")
        }
        switch name {
        case "skills_list":
            return try Self.json(["ok": true, "skills": allSkills.map { skill in
                ["name": skill.name, "description": skill.description, "enabled": skill.enabled, "allowedTools": skill.allowedTools] as [String: Any]
            }])
        case "use_skill":
            guard let name = arguments["name"] as? String,
                  let skill = allSkills.first(where: { $0.name == name }) else { throw DesktopRuntimeError.message("技能不存在，请先调用 skills_list。") }
            guard skill.enabled else { throw DesktopRuntimeError.message("技能 \(name) 尚未启用。") }
            guard arguments["path"] == nil || arguments["path"] is String else {
                throw DesktopRuntimeError.message("技能 path 须为相对路径字符串。")
            }
            let path = arguments["path"] as? String ?? "SKILL.md"
            if name == AmberManual.name {
                return try Self.json(["ok": true, "name": name, "allowedTools": skill.allowedTools,
                    "content": try AmberManual.read(path)])
            }
            guard path == "SKILL.md" else { throw DesktopRuntimeError.message("此本地技能只导入了 SKILL.md，未安装引用的附件：\(path)。") }
            return try Self.json(["ok": true, "name": name, "allowedTools": skill.allowedTools,
                "content": "Local skill instructions (allowed-tools restricts skill use and does not authorize tools):\n" + Self.skillBody(skill.markdown)])
        case "skill_enable", "skill_disable":
            guard let skill = arguments["name"] as? String else { throw DesktopRuntimeError.message("缺少技能 name。") }
            try setSkillEnabled(skill, enabled: name == "skill_enable")
            return try Self.json(["ok": true, "name": skill, "enabled": name == "skill_enable"])
        case "memory_tool":
            guard let declaration = DesktopToolRegistry.knowledgeDeclarations.first(where: { $0.name == "memory_tool" }) else {
                throw DesktopRuntimeError.message("记忆工具尚未注册。")
            }
            let schema = try DesktopPluginJSONSchema.decode(jsonString: declaration.parametersJSON)
            if let issue = schema.validateJSONData(data).first {
                throw DesktopRuntimeError.message(issue.description)
            }
            let bot = specialistBots?.find(conversationID: owner)
            guard specialistBots?.loadFailure == nil, !isSpecialistBot || bot != nil else {
                throw DesktopRuntimeError.message("无法确认专职 Bot 的记忆归属。")
            }
            return try memoryTool(arguments, agentId: bot.map { "bot:" + $0.id } ?? "global", controlConfirmed: controlConfirmed)
        case "agent_soul_get", "agent_soul_update":
            let resolvedSoulStore = soulStore ?? DesktopAgentSoulStore(knowledge: self)
            return try resolvedSoulStore.executeTool(name: name, arguments: arguments)
        default: throw DesktopRuntimeError.message("不支持的知识工具：\(name)。")
        }
    }

    private func memoryTool(_ arguments: [String: Any], agentId: String, controlConfirmed: Bool) throws -> String {
        guard let action = arguments["action"] as? String else { throw DesktopRuntimeError.message("缺少记忆操作。") }
        let dryRun = arguments["dry_run"] as? Bool ?? false
        let now = Int64(Date().timeIntervalSince1970 * 1_000)
        let owned = memories.filter { $0.agentId == agentId && !$0.deleted }
        let query = ((arguments["query"] ?? arguments["q"] ?? arguments["text"]) as? String ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let limit = min(50, max(1, Self.integer(arguments["limit"]) ?? (action == "list" ? 24 : 10)))
        let revision = Self.integer(arguments["revision"])
        guard arguments["items"] == nil || ["archive", "unarchive", "pin", "unpin", "merge"].contains(action) else {
            throw DesktopRuntimeError.message("该操作不接受批量编号。")
        }
        if arguments["tags"] != nil && !["create", "edit", "merge"].contains(action) {
            throw DesktopRuntimeError.message("请在新增、编辑或合并时设置标签。")
        }
        if arguments["local_only"] != nil && !["create", "edit"].contains(action) {
            throw DesktopRuntimeError.message("仅支持在单条新增或编辑时设置 local_only。")
        }
        switch action {
        case "list", "search", "query", "status":
            let state = arguments["state"] as? String ?? "active"
            let scope = arguments["scope"] as? String ?? "all"
            let results = owned.filter { row in
                guard scope == "all" || row.scope.rawValue == scope else { return false }
                if state == "archived" && !row.archived { return false }
                if state == "active" && (row.archived || (row.expiresAt ?? .max) <= now) { return false }
                return action == "list" || query.isEmpty || Self.safeText(row.content).localizedCaseInsensitiveContains(query)
                    || row.tags.contains { Self.safeText($0).localizedCaseInsensitiveContains(query) }
                    || row.topicTitle.map { Self.safeText($0).localizedCaseInsensitiveContains(query) } == true
            }.sorted { $0.pinned != $1.pinned ? $0.pinned : $0.updatedAt > $1.updatedAt }
            let limited = results.prefix(action == "status" ? 0 : limit)
            return try Self.json(["ok": true, "action": action, "state": state, "memories": try limited.map { try memoryOutput($0) },
                "count": limited.count, "total": results.count, "truncated": results.count > limited.count])
        case "read":
            let record = try memory(arguments, agentId: agentId)
            return try Self.json(["ok": true, "action": action, "memory": try memoryOutput(record)])
        case "create", "edit":
            guard action != "create" || (arguments["id"] == nil && revision == nil) else {
                throw DesktopRuntimeError.message("新增记忆不能指定已有编号或版本。")
            }
            let original = action == "edit" ? try memory(arguments, agentId: agentId) : DesktopMemoryRecord(content: "")
            if let revision, revision != original.updatedAt {
                return try Self.json(["ok": false, "action": action, "results": [receipt(original, "conflict")]])
            }
            var fields = try Self.object(original)
            let editable = ["content", "scope", "kind", "sourceConversationId", "sourceMessageIds", "supersedesIds", "expiresAt", "confidence", "pinned", "archived", "tags", "local_only"]
            guard editable.contains(where: { arguments[$0] != nil }) else { throw DesktopRuntimeError.message("缺少记忆修改内容。") }
            for key in editable where arguments.keys.contains(key) {
                fields[key == "local_only" ? "localOnly" : key] = arguments[key]
            }
            if let tags = arguments["tags"] { fields["tags"] = try Self.checkedTags(tags) }
            var record = try JSONDecoder().decode(DesktopMemoryRecord.self, from: JSONSerialization.data(withJSONObject: fields))
            if agentId != "global" { record.assistantId = agentId }
            guard record.supersedesIds.allSatisfy({ id in id != record.id && owned.contains { $0.id == id } }) else {
                throw DesktopRuntimeError.message("无法引用自身或其他化身的记忆。")
            }
            guard record.kind != .topic, original.kind != .topic else { throw DesktopRuntimeError.message("主题是聚合记录，不能手动编辑。") }
            if record.expiresAt == 0 || (original.archived && !record.archived && (record.expiresAt ?? .max) <= now) {
                record.expiresAt = nil
            }
            record.content = record.content.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !record.content.isEmpty, record.content.count <= 64_000 else { throw DesktopRuntimeError.message("记忆正文须为 1–64000 字符。") }
            if action == "edit", !dryRun, !controlConfirmed, !Self.isSyncEligible(original),
               record.scope != .shortTerm, !record.localOnly,
               original.scope == .shortTerm || original.localOnly || arguments["scope"] != nil {
                return try Self.json(["ok": false, "status": "approval_required"])
            }
            let changed = record != original
            let saved = changed && !dryRun ? try saveMemory(record) : original
            let status = !changed ? "unchanged" : dryRun ? "would_change" : action == "create" ? "created" : "updated"
            if dryRun && action == "create" { return try Self.json(["ok": true, "action": action, "status": status]) }
            return try Self.json(["ok": true, "action": action, "memory": try memoryOutput(saved), "results": [receipt(saved, status)]])
        case "archive", "unarchive", "pin", "unpin", "merge":
            return try mutateMemories(arguments, action: action, owned: owned, now: now, dryRun: dryRun)
        case "delete":
            let record = try memory(arguments, agentId: agentId)
            if let revision, revision != record.updatedAt {
                return try Self.json(["ok": false, "action": action, "results": [receipt(record, "conflict")]])
            }
            if !dryRun { try deleteMemory(id: record.id) }
            return try Self.json(["ok": true, "action": action, "id": record.id, "status": dryRun ? "would_delete" : "deleted"])
        case "wiki_read", "wiki_search", "wiki_edit", "wiki_history", "wiki_revert":
            return try memoryWiki(arguments, action: action, agentId: agentId, query: query, limit: limit, dryRun: dryRun)
        default: throw DesktopRuntimeError.message("不支持的记忆操作。")
        }
    }

    private func mutateMemories(_ arguments: [String: Any], action: String, owned: [DesktopMemoryRecord],
                                now: Int64, dryRun: Bool) throws -> String {
        let batch = arguments["items"] as? [[String: Any]]
        guard (batch == nil) != (arguments["id"] == nil), batch == nil || arguments["revision"] == nil else {
            throw DesktopRuntimeError.message("请只提供 id 或 items，批量操作把 revision 写在每一项内。")
        }
        let items = batch ?? [arguments]
        let ids = items.compactMap { Self.integer($0["id"]) }
        guard (1...50).contains(items.count), ids.count == items.count, Set(ids).count == items.count else {
            throw DesktopRuntimeError.message("请提供 1–50 个不重复的记忆编号。")
        }
        let records = Dictionary(uniqueKeysWithValues: owned.map { ($0.id, $0) })
        var results: [Int: [String: Any]] = [:]
        var changes: [DesktopMemoryRecord] = []
        for (id, item) in zip(ids, items) {
            guard var row = records[id] else {
                results[id] = ["id": id, "status": "not_found", "archived": NSNull(), "revision": NSNull(), "sync": "failed"]
                continue
            }
            if let revision = Self.integer(item["revision"]), revision != row.updatedAt {
                results[id] = receipt(row, "conflict")
                continue
            }
            if action == "merge" { changes.append(row); continue }
            switch action {
            case "archive": row.archived = true
            case "unarchive":
                if row.archived && (row.expiresAt ?? .max) <= now { row.expiresAt = nil }
                row.archived = false
            case "pin", "unpin": row.pinned = action == "pin"
            default: throw DesktopRuntimeError.message("操作无效。")
            }
            if row == records[id] { results[id] = receipt(row, "unchanged") }
            else { changes.append(row) }
        }
        let valid = results.values.allSatisfy { $0["status"] as? String == "unchanged" }
        if action == "merge" {
            guard ids.count >= 2 else { throw DesktopRuntimeError.message("合并需要至少两条记忆，首条为目标。") }
            if valid {
                guard changes.allSatisfy({ !$0.archived && $0.kind != .topic }) else { throw DesktopRuntimeError.message("仅能合并未归档的普通记忆。") }
                let text = (arguments["content"] as? String ?? changes.map(\.content).joined(separator: "\n"))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty, text.count <= 64_000 else { throw DesktopRuntimeError.message("合并正文须为 1–64000 字符。") }
                let privateInput = changes.contains { !Self.isSyncEligible($0) }
                if let tags = arguments["tags"] { changes[0].tags = try Self.checkedTags(tags) }
                if let raw = arguments["kind"] as? String {
                    guard let kind = DesktopMemoryKind(rawValue: raw), kind != .topic else {
                        throw DesktopRuntimeError.message("记忆类型无效。")
                    }
                    changes[0].kind = kind
                }
                if let confidence = arguments["confidence"] as? Double { changes[0].confidence = confidence }
                if let raw = arguments["scope"] as? String {
                    guard let scope = DesktopMemoryScope(rawValue: raw) else { throw DesktopRuntimeError.message("记忆层级无效。") }
                    if changes[0].agentId == "global" { changes[0].assistantId = scope.assistantID }
                    changes[0].scope = scope
                }
                if let pinned = arguments["pinned"] as? Bool { changes[0].pinned = pinned }
                if let expiry = Self.integer(arguments["expiresAt"]) { changes[0].expiresAt = expiry == 0 ? nil : Int64(expiry) }
                changes[0].content = text
                if privateInput && Self.isSyncEligible(changes[0]) {
                    throw DesktopRuntimeError.message("不能将仅本机的记忆并入可同步的目标。")
                }
                changes[0].supersedesIds = Array(Set(changes[0].supersedesIds + ids.dropFirst())).sorted()
                for index in changes.indices.dropFirst() { changes[index].archived = true }
            } else {
                for row in changes { results[row.id] = receipt(row, "skipped") }
                changes.removeAll()
            }
        }
        if dryRun {
            for row in changes {
                if let previous = records[row.id] { results[row.id] = receipt(previous, "would_change") }
            }
        } else if !changes.isEmpty {
            for saved in try saveMemoryChanges(changes) { results[saved.id] = receipt(saved, "updated") }
        }
        return try Self.json(["ok": valid, "action": action, "dry_run": dryRun, "results": ids.compactMap { results[$0] }])
    }

    private func receipt(_ row: DesktopMemoryRecord, _ status: String) -> [String: Any] {
        ["id": row.id, "revision": row.updatedAt, "archived": row.archived, "status": status,
         "sync": status == "conflict" ? "conflict" : syncState(row)]
    }

    private func syncState(_ row: DesktopMemoryRecord) -> String {
        guard Self.isSyncEligible(row) else { return "local_only" }
        guard let coordinator = memorySyncCoordinator, coordinator.canUpload(row) else { return "disabled" }
        return row.dirty ? "pending" : row.syncedRev > 0 ? "synced" : "failed"
    }

    private func memoryOutput(_ row: DesktopMemoryRecord) throws -> [String: Any] {
        var output = try Self.object(row)
        output["revision"] = row.updatedAt
        output["local_only"] = row.localOnly
        output["sync"] = syncState(row)
        for (key, value) in output {
            if let text = value as? String { output[key] = Self.safeText(text) }
            if let texts = value as? [String] { output[key] = texts.map { Self.safeText($0) } }
        }
        return output
    }

    private static func checkedTags(_ raw: Any) throws -> [String] {
        guard let tags = raw as? [String], tags.count <= 20 else { throw DesktopRuntimeError.message("标签最多 20 个。") }
        let trimmed = tags.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard Set(trimmed).count == trimmed.count, trimmed.allSatisfy({
            (1...40).contains($0.count) && safeText($0) == $0 && !$0.lowercased().hasPrefix("cloud:")
        }) else { throw DesktopRuntimeError.message("标签须为 1–40 字的非敏感文本且不重复。") }
        return trimmed
    }

    private static func safeText(_ text: String) -> String {
        if text.contains("PRIVATE KEY-----") { return DesktopHistoryRedaction.mask }
        return DesktopHistoryRedaction.redact(IOSCredentialRedactor.redactCredentials(text))
    }

    // Handwritten revisions are local to this persona. The generated index never persists memory text.
    private func memoryWiki(_ args: [String: Any], action: String, agentId: String,
                            query: String, limit: Int, dryRun: Bool) throws -> String {
        struct Entry: Codable { let revision: Int; let content: String }
        let folder = directory.appendingPathComponent("memory-wiki", isDirectory: true)
        let url = folder.appendingPathComponent(Secrets.sha256(agentId) + ".json")
        var history = FileManager.default.fileExists(atPath: url.path)
            ? try JSONDecoder().decode([Entry].self, from: Data(contentsOf: url)) : []
        let revision = history.last?.revision ?? 0
        let text = history.last?.content ?? ""
        switch action {
        case "wiki_history":
            let list: [[String: Any]] = history.reversed().prefix(limit).map {
                ["revision": $0.revision, "content": Self.safeText($0.content)]
            }
            return try Self.json(["ok": true, "revision": revision, "history": list])
        case "wiki_edit", "wiki_revert":
            if let expected = Self.integer(args["revision"]), expected != revision {
                return try Self.json(["ok": false, "status": "conflict", "revision": revision])
            }
            let replacement: String?
            if action == "wiki_revert" {
                guard let target = Self.integer(args["target_revision"]) else { throw DesktopRuntimeError.message("缺少 target_revision。") }
                replacement = history.first { $0.revision == target }?.content
            } else { replacement = args["content"] as? String }
            guard let replacement, replacement.count <= 64_000 else { throw DesktopRuntimeError.message("版本不存在或内容无效。") }
            if action == "wiki_edit", DesktopHistoryRedaction.isPlaceholderCredential(replacement)
                || replacement.contains(IOSCredentialRedactor.mask) || replacement.contains(DesktopHistoryRedaction.mask)
                || replacement.localizedCaseInsensitiveContains("[redacted]") || replacement.localizedCaseInsensitiveContains("<redacted>")
                || replacement.contains("[已隐藏]") {
                throw DesktopRuntimeError.message("不能把脱敏占位符写入 Wiki。")
            }
            if replacement == text || dryRun {
                return try Self.json(["ok": true, "status": replacement == text ? "unchanged" : "would_change", "revision": revision])
            }
            history.append(.init(revision: revision + 1, content: replacement))
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let temporary = folder.appendingPathComponent(UUID().uuidString)
            let fd = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw DesktopRuntimeError.message("无法创建 Wiki 版本文件。") }
            defer { unlink(temporary.path) }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            try handle.write(contentsOf: JSONEncoder().encode(history))
            try handle.close()
            guard rename(temporary.path, url.path) == 0 else { throw DesktopRuntimeError.message("保存 Wiki 失败。") }
            return try Self.json(["ok": true, "status": "updated", "revision": revision + 1, "sync": "local_only"])
        default:
            let matches: (String) -> Bool = { query.isEmpty || Self.safeText($0).localizedCaseInsensitiveContains(query) }
            let index = recall(query: "", limit: memories.count, agentId: agentId).filter { matches($0.content) }
            let rows: [[String: Any]] = index.prefix(limit).map {
                ["id": $0.id, "revision": $0.updatedAt, "content": String(Self.safeText($0.content).prefix(240))]
            }
            return try Self.json(["ok": true, "revision": revision, "content": matches(text) ? Self.safeText(text) : "",
                                  "index": rows, "total": index.count])
        }
    }

    private func memory(_ arguments: [String: Any], agentId: String) throws -> DesktopMemoryRecord {
        guard let id = Self.integer(arguments["id"]), let record = memories.first(where: { $0.id == id && $0.agentId == agentId }) else {
            throw DesktopRuntimeError.message("记忆 id 缺失或不存在，请先调用 memory_tool list。")
        }
        return record
    }

    private static func integer(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.doubleValue.isFinite, number.doubleValue.rounded() == number.doubleValue else { return nil }
        return Int(exactly: number)
    }
    private static func object(_ record: DesktopMemoryRecord) throws -> [String: Any] {
        guard let object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(record)) as? [String: Any] else {
            throw DesktopRuntimeError.message("记忆序列化失败。")
        }
        return object
    }
    private static func json(_ object: [String: Any]) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self)
    }

    // Keep the bundled reference in sync with docs/skills. Only the Mac host supplies
    // these tools and its candidate-package workflow when loading the built-in skill.
    nonisolated static let macPluginDevelopmentSkillMarkdown = builtInPluginDevelopmentSkillMarkdown
        .replacingOccurrences(of: "allowed-tools: [",
            with: "allowed-tools: [plugin_sdk, plugin_read, plugin_validate, plugin_test, ")
        + "\n\n" + #"""
## Mac 宿主自检

- 先用 `plugin_sdk` 核对宿主支持的接口。修改已有插件时，用 `plugin_list` 确认 ID，再用 `plugin_read({"plugin_id":"<id>"})` 回读当前清单和源码。
- 用 `plugin_validate({"path":"<id>"})` 校验候选包，再用 `plugin_test({"path":"<id>","tool":"<工具名>","inputs":{}})` 在宿主隔离环境试跑，按工具参数填写样例。核对结果及两次返回的 `candidate_hash`，有改动就重新校验和试跑。试跑不会注册或安装插件。
"""#

    nonisolated static let builtInPluginDevelopmentSkillMarkdown = #"""
---
name: plugin-development
description: >
  指导在 Amber macOS 中设计、编写、自检与安装验证 amber.plugin.v3 扩展插件（默认使用 v3：含自定义 WebView 视图决策、最小权限原则、常驻生命周期、26 项 Bridge API、高风险审批门禁，以及 plugin_install / plugin_list 与设置页导入验证）。
allowed-tools: [skills_list, use_skill, workspace_file_list, workspace_file_read, workspace_file_write, workspace_list, workspace_read, workspace_write, plugin_install, plugin_list]
---

# Amber macOS 插件开发技能（`plugin-development` · 默认 `amber.plugin.v3`）

本技能指导为 Amber macOS 编写符合 **`amber.plugin.v3`** 协议（向下兼容 `amber.plugin.v2`）与 Arquiel Design 2.0 规范的扩展插件。Amber 自己编写新插件时**默认使用 `amber.plugin.v3`**。完整参考实现见仓库内的 `examples/plugins/kanban-board/`，开发者文档见 `docs/plugins.md`。

## 一、核心铁律与安全边界（必须遵守）

1. **严禁静默安装或直接启用插件**：
   - 在会话中起草插件时，先在当前会话工作区创建插件目录（如 `<id>/plugin.json`、`<id>/main.js` 及可选的 `<id>/index.html`），切勿直接散落写入 `~/Library/Application Support/Amber/plugins/`。
   - 草稿生成并完成自检清单后，优先调用高风险工具 `plugin_install`（传入工作区相对路径如 `{"path": "<id>"}`；若升级或覆盖已有同名插件，须核对新旧版本差异并显式传 `"overwrite": true`），由用户在 Mac 主窗口审批卡片上核对插件名称、版本与申请权限后批准安装，随后调用只读工具 `plugin_list` 验证插件状态、权限与已注册工具/视图（或引导用户通过 **「设置 (`⌘,`) → 插件 → + 导入插件」** 在权限审批弹窗中确认并安装）。
2. **保留 ID 与核心插件边界**：
   - 官方内置扩展插件保留 ID 为 `feishu_calendar`、`apple_schedule`、`watchtower`，第三方插件禁止使用。
   - 5 个一级核心插件 ID 为 `task_board`、`knowledge`、`collaborations`、`recipes`、`image_generation`。
   - `capabilities.hostModules`（如 `["calendar"]`）**仅供官方内置插件使用**，第三方插件声明会被直接拒绝。
3. **写类工具的高风险审批边界（High-Risk Gate）**：
   - 工具 `effect` 仅支持 `"pure"`、`"networkRead"`、`"idempotent"`、`"sideEffect"`。
   - `"pure"` 与 `"networkRead"` 为只读工具，免审批直接执行，但**严禁调用 `amber.workspace.write`**。
   - `"idempotent"` 与 `"sideEffect"`（含任何工作区写入或外部网络写入）**均属于高风险操作（High Risk）**：必须在 Mac 桌面端主窗口由用户人工批准，不受普通「自动批准」开关豁免；通知横幅、锁屏界面与手机端远程审批对高风险工具**只能拒绝、不能批准**。

---

## 二、架构决策：如何决定是否需要自定义 UI 與如何按最小权限原则选权限

### 1. 如何决定是否需要自定义 UI（`ui.views`）

| 场景需求 | 推荐方案 | 是否需要 `ui.views` (`WKWebView`) |
| --- | --- | --- |
| 纯数据处理、格式转换、单次外部 API 查询供大模型调用 | 仅声明 `tools` + `ui.commands` | **不需要**（保持轻量无界面） |
| 仅在右侧栏展示 1–5 条只读状态摘要与快捷提问按钮 | 使用声明式 `ui.inspectorCards` | **不需要**（零 WebView 开销） |
| 需要拖拽看板（Kanban）、可视化图表、多字段交互表单、富媒体预览或独立工作台 | 在 `ui.views` 中声明 `slot`（`workspace` / `left_sidebar` / `right_sidebar` / `inspector` / `modal` / `settings`）并提供 `index.html` | **需要**（同时声明 `"ui.views"` 权限） |

### 2. 如何按最小权限原则（Least Privilege）选择 `permissions`

在 `amber.plugin.v3` 中，未声明的权限在调用对应 Bridge API 时会立即被拦截（`E_PERMISSION_DENIED`）。请**只申请插件实际用到的权限**，并配合 `capabilities` 进一步收窄子目录与域名：

- **只读本地配置**：仅加 `"settings"`（绝不读取 `secret` 钥匙串字段）。
- **插件私有键值持久化**：仅加 `"storage"`（读写插件专属 `storage.json`）。
- **读取会话工作区特定子目录**：加 `"workspace.read"`，并在 `capabilities.workspaceReadPrefixes` 中明确列出最小子目录前缀（如 `["kanban/"]`，切勿无故申请整个工作区）。
- **写入会话工作区特定子目录**：加 `"workspace.write"`（高风险），并在 `capabilities.workspaceWritePrefixes` 中限定最小子目录前缀（如 `["kanban/"]`）。
- **访问外部 HTTPS 接口**：按目标域名逐个声明 `"http:<domain>"`（高风险，例如 `"http:api.github.com"`），同时填入 `capabilities.networkDomains`，严禁使用明文 `http://`。
- **向智能体暴露工具**：加 `"agent.tools"`（高风险）。
- **渲染自定义 WebView 界面或弹窗通知**：加 `"ui.views"`。
- **注册斜杠命令或事件通信**：按需添加 `"commands"`、`"events"`。

---

## 三、目录结构与模板规范（参考 `examples/plugins/kanban-board/`）

### 1. 标准 `amber.plugin.v3` 目录结构

```text
<plugin-id>/
├── plugin.json    # 必填：manifest_version: 3, schema: "amber.plugin.v3", permissions, tools, ui
├── main.js        # 必填：onload() / onunload() 生命周期与后台工具实现
├── index.html     # 可选（当声明 ui.views 时必填）：通过 amber-plugin://<id>/ 加载
├── styles.css     # 可选：直接使用宿主注入的 --amber-* 主题 CSS 变量
└── board.js       # 可选：前端交互脚本，通过 window.amber.* 调用 Promise Bridge API
```

### 2. 全量 26 项沙箱与 WebView Bridge API（`amber.*` / `window.amber.*`）

宿主在后台 `JSContext`（`amber.*`）与前端 `WKWebView`（`window.amber.*`）中统一注入以下 26 个冻结 API：

| 命名空间 | 注入 API 列表 | 所需权限与行为说明 |
| --- | --- | --- |
| `settings` | `amber.settings.get`、`amber.settings.set`、`amber.settings.getAll` | 需 `"settings"`。读取/修改非敏感配置项（或内置 `"today"` / `"mode"`）；`secret` 字段加密存于 macOS Keychain，对 JS 恒返回 `""`。 |
| `storage` | `amber.storage.get`、`amber.storage.set`、`amber.storage.remove`、`amber.storage.keys`、`amber.storage.all` | 需 `"storage"`。读写插件专属 `storage.json`（支持任意 JSON 对象/数组，上限 10 MB）。 |
| `workspace` | `amber.workspace.read`、`amber.workspace.write`、`amber.workspace.list`、`amber.workspace.watch` | 读/列目录/监听需 `"workspace.read"`；写入需 `"workspace.write"` 且工具 `effect` 必须为 `"sideEffect"` 或 `"idempotent"`。严格拦截 `..` 路径穿越、绝对路径与符号链接。 |
| `http` | `amber.http.fetch` | 需 `"http:<domain>"`。仅允许 `https://` 且目标域名必须命中白名单，20 秒超时，返回 `{ ok, status, body, text, json }`。 |
| `commands` | `amber.commands.register`、`amber.commands.list` | 需 `"commands"`。动态注册或列出 `/` 斜杠指令与 `⌘K` 命令面板动作。 |
| `events` | `amber.events.on`、`amber.events.off`、`amber.events.emit` | 需 `"events"`。监听宿主事件（`conversation:changed`、`workspace:file_changed`、`theme:changed` 等）或在后台与多个 WebView 之间广播自定义事件。 |
| `ui` | `amber.ui.notice`、`amber.ui.confirm`、`amber.ui.openView`、`amber.ui.openModal`、`amber.ui.closeModal` | 需 `"ui.views"`。发送通知提示、弹出原生确认框、切换主工作区/侧栏插件视图或开关自定义模态弹窗。 |
| `agent` | `amber.agent.registerTool`、`amber.agent.getConversation`、`amber.agent.insertToComposer` | 需 `"agent.tools"`。动态注册智能体工具、获取当前会话脱敏摘要、将提示词安全填入底部输入框。 |

---

## 四、最小完整可运行模板（`note_helper` · `amber.plugin.v3`）

### 1. `note_helper/plugin.json`

```json
{
  "manifest_version": 3,
  "schema": "amber.plugin.v3",
  "id": "note_helper",
  "name": "会议纪要助手",
  "version": "3.0.0",
  "description": "统计纪要字数、附加统一前缀并归档到当前会话工作区。",
  "icon": "doc.text.magnifyingglass",
  "main": "main.js",
  "dev_reload": true,
  "permissions": [
    "workspace.read",
    "workspace.write",
    "agent.tools",
    "storage",
    "commands",
    "events",
    "settings"
  ],
  "capabilities": {
    "networkDomains": [],
    "workspaceReadPrefixes": ["notes/"],
    "workspaceWritePrefixes": ["notes/"]
  },
  "settings_schema": [
    {
      "key": "prefix",
      "title": "纪要标题前缀",
      "kind": "string",
      "placeholder": "【项目纪要】",
      "defaultValue": "【项目纪要】",
      "help": "每次格式化会议纪要时自动加在最前面的前缀。"
    }
  ],
  "tools": [
    {
      "name": "format_note",
      "description": "格式化会议纪要文本并统计累计运行次数。",
      "effect": "pure",
      "entry": "formatNote",
      "input_schema": {
        "type": "object",
        "properties": {
          "text": {
            "type": "string",
            "description": "原始会议记录内容"
          }
        },
        "required": ["text"],
        "additionalProperties": false
      }
    },
    {
      "name": "save_note",
      "description": "将整理好的会议纪要写入当前会话工作区 notes/ 目录。",
      "effect": "sideEffect",
      "entry": "saveNote",
      "input_schema": {
        "type": "object",
        "properties": {
          "filename": {
            "type": "string",
            "description": "保存在 notes/ 下的文件名，例如 weekly.md"
          },
          "text": {
            "type": "string",
            "description": "纪要正文内容"
          }
        },
        "required": ["filename", "text"],
        "additionalProperties": false
      }
    }
  ],
  "ui": {
    "inspectorCards": [
      {
        "id": "note_summary",
        "title": "纪要助手状态",
        "symbol": "doc.text.magnifyingglass",
        "entry": "renderNoteInspector"
      }
    ],
    "workspaceViews": [
      {
        "id": "note_board",
        "title": "纪要工作台",
        "symbol": "doc.text",
        "subtitle": "查看已格式化的纪要统计与快捷整理命令。"
      }
    ],
    "commands": [
      {
        "id": "cmd_format_note",
        "title": "格式化当前会议纪要",
        "slash": "/note-format",
        "symbol": "doc.badge.gearshape",
        "prompt_template": "请调用 plugin__note_helper__format_note 工具，帮我将以下会议记录整理为标准纪要：\n"
      }
    ]
  }
}
```

### 2. `note_helper/main.js`

```javascript
function onload() {
  amber.events.on("workspace:file_changed", function () {});
}

function onunload() {}

function formatNote(input) {
  const prefix = amber.settings.get("prefix") || "【纪要】";
  const rawText = String((input && input.text) || "").trim();
  const runs = Number(amber.storage.get("runs") || "0") + 1;
  const formatted = prefix + rawText;
  amber.storage.set("runs", String(runs));
  amber.storage.set("last_note", formatted);

  return {
    ok: true,
    formatted: formatted,
    char_count: rawText.length,
    run_count: runs
  };
}

function saveNote(input) {
  const name = String((input && input.filename) || "summary.md").replace(/^\/+/, "");
  const path = name.indexOf("notes/") === 0 ? name : "notes/" + name;
  const content = String((input && input.text) || "");
  amber.workspace.write(path, content);
  return {
    ok: true,
    saved_path: path,
    read_back: amber.workspace.read(path)
  };
}

function renderNoteInspector() {
  const runs = Number(amber.storage.get("runs") || "0");
  const lastNote = amber.storage.get("last_note");
  if (!lastNote) {
    return {
      statusBadge: "待命",
      emptyMessage: "尚未整理纪要，输入 /note-format 即可快速开始。",
      items: []
    };
  }
  return {
    statusBadge: "已处理 " + runs + " 次",
    emptyMessage: "暂无纪要记录",
    items: [
      {
        id: "latest_note",
        badge: "最近纪要",
        title: lastNote,
        subtitle: "累计执行 " + runs + " 次",
        actionTitle: "继续润色",
        prompt: "请基于以下纪要继续提炼行动项：\n" + lastNote
      }
    ]
  };
}
```

> 若需编写带拖拽自定义 WebView 界面的插件，请直接参考 `examples/plugins/kanban-board/` 中的 `plugin.json`、`main.js`、`index.html`、`styles.css` 与 `board.js`。

---

## 五、交付前自检清单与安装验证流程

### 1. 必做自检清单（6 项）

1. [ ] **ID 与目录名一致**：文件夹名与 `plugin.json` 的 `id` 完全一致，符合 `^[a-z][a-z0-9_-]*$`（2–32 位），且未占用 `feishu_calendar`、`apple_schedule`、`watchtower`。
2. [ ] **权限声明完整且遵循最小权限原则**：`permissions` 数组已完整覆盖代码中调用的每一个 `amber.*` 命名空间能力，未申请多余权限；敏感凭据在 `settings_schema` 中均标记为 `"kind": "secret"`。
3. [ ] **没有路径或域名越界**：`capabilities.workspaceReadPrefixes` / `workspaceWritePrefixes` 与实际读写子目录严格匹配，无 `..` 路径穿越或绝对路径；`http:<domain>` 与 `capabilities.networkDomains` 仅填写纯 HTTPS 域名，未声明 `hostModules`。
4. [ ] **写类工具走高风险审批**：凡调用 `amber.workspace.write` 或发起外部写入的工具（无论静态声明还是 `amber.agent.registerTool` 动态注册），`effect` 均已声明为 `"sideEffect"` 或 `"idempotent"`。
5. [ ] **Schema 与静态资源合规**：每个工具的 `input_schema` 顶层均为 `"type": "object"`；所有 `ui.views` 的 `entry` HTML 与静态资源均通过 `amber-plugin://<id>/` 引用且无内联外链脚本。
6. [ ] **安装与验证闭环**：通过 `plugin_install`（或引导用户前往 **设置 (`⌘,`) → 插件 → + 导入插件** 批准权限并安装），随后使用 `plugin_list` 验证插件已启用且工具与视图均已注册。
"""#
}
