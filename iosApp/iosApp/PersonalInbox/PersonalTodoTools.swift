import Foundation
@preconcurrency import Shared

/// Resident, approval-free local tools (`todo_add`, `todo_complete`, `todo_list`) letting both
/// the main persona and specialist bots maintain the user's Tasks action inbox and recent recap.
enum PersonalTodoToolCatalog {
    nonisolated static let addToolName = "todo_add"
    nonisolated static let completeToolName = "todo_complete"
    nonisolated static let listToolName = "todo_list"

    nonisolated static let toolNames: Set<String> = [
        addToolName,
        completeToolName,
        listToolName,
    ]

    nonisolated static let guidancePrompt: String = """
    Tasks inbox & recap (`todo_add` / `todo_complete` / `todo_list`):
    - Use distilled, natural human-readable titles (never raw placeholders or IDs).
    - Record with `todo_add(kind="todo")` when the user delegates a concrete task or asks to track/follow up on something; call `todo_complete(..., result_summary=...)` once finished.
    - Whenever the user mentions a concrete date, deadline, appointment, or preparation time (e.g. a medical exam requiring fasting the night before), ALWAYS pass structured ISO8601 `due_at` and/or `remind_at` so Amber Cloud can remind them on time.
    - When you finish a substantial multi-step task directly in chat, you may file a brief recap via `todo_add(kind="done", title=..., result_summary=...)`.
    - When you spot a genuinely overlooked follow-up or high-value next action from conversation or memory, surface it via `todo_add(kind="suggested", title=..., note=...)`.
    - Never record casual chit-chat or trivial greetings.
    """

    nonisolated static var declarations: [Tool] {
        [
            makeTool(
                name: addToolName,
                description: "Record a clear, human-readable item in the user's Tasks inbox: a delegated/pending to-do (kind=\"todo\"), an overlooked follow-up or proactive suggestion (kind=\"suggested\"), or a newly completed substantial task for recap (kind=\"done\" with result_summary).",
                schema: """
                {
                  "type": "object",
                  "properties": {
                    "title": {
                      "type": "string",
                      "description": "Concise, human-readable summary title (e.g. 核对 GTA VI 发售日并整理历代发售表). Never use raw placeholders like 生成回复 or UUIDs."
                    },
                    "note": {
                      "type": "string",
                      "description": "Optional short context, key details, or why this suggestion is worth doing."
                    },
                    "kind": {
                      "type": "string",
                      "enum": ["todo", "suggested", "done"],
                      "description": "Item bucket: \\"todo\\" (default, active task), \\"suggested\\" (overlooked follow-up or worthwhile next action), or \\"done\\" (substantial task just completed, filed into recent recap)."
                    },
                    "result_summary": {
                      "type": "string",
                      "description": "Optional one-line outcome summary when kind=\\"done\\" so the user can recall what was accomplished at a glance."
                    },
                    "pinned": {
                      "type": "boolean",
                      "description": "Optional. Pin urgent or high-priority items to the top. Defaults to false."
                    },
                    "due_at": {
                      "type": "string",
                      "description": "Optional ISO8601 deadline or event time with timezone (e.g. 2026-12-13T08:00:00+08:00)."
                    },
                    "remind_at": {
                      "type": "string",
                      "description": "Optional ISO8601 proactive reminder time with timezone (e.g. 2026-12-12T21:30:00+08:00)."
                    }
                  },
                  "required": ["title"],
                  "additionalProperties": false
                }
                """
            ),
            makeTool(
                name: completeToolName,
                description: "Mark an existing to-do item as completed (with an optional one-line result_summary for recap) or reopen it by setting completed=false.",
                schema: """
                {
                  "type": "object",
                  "properties": {
                    "id": {
                      "type": "string",
                      "description": "Exact todo id returned by todo_add or todo_list."
                    },
                    "title": {
                      "type": "string",
                      "description": "Todo title (exact or keyword match) when id is not handy."
                    },
                    "completed": {
                      "type": "boolean",
                      "description": "Defaults to true. Set false to reopen a completed item."
                    },
                    "result_summary": {
                      "type": "string",
                      "description": "Optional concise outcome summary shown in the recent recap."
                    }
                  },
                  "additionalProperties": false
                }
                """
            ),
            makeTool(
                name: listToolName,
                description: "List items in the user's Tasks inbox (active to-dos, suggestions, and optionally recently completed recap items).",
                schema: """
                {
                  "type": "object",
                  "properties": {
                    "include_completed": {
                      "type": "boolean",
                      "description": "Optional. Include completed recap items. Defaults to false."
                    },
                    "kind": {
                      "type": "string",
                      "description": "Optional filter: \\"todo\\", \\"suggested\\", \\"done\\", or \\"all\\"."
                    }
                  },
                  "additionalProperties": false
                }
                """
            ),
        ]
    }

    private nonisolated static func makeTool(name: String, description: String, schema: String) -> Tool {
        let base = IosToolExposureBridgeKt.createDynamicWorkflowToolDeclaration(
            toolId: name,
            version: "1",
            description: description,
            inputsJson: schema,
            effectClass: "pure"
        )
        return Tool(
            name: base.name,
            description: base.description_,
            parameters: base.parameters,
            systemPrompt: base.systemPrompt,
            needsApproval: false,
            allowsAutoApproval: true,
            mandatoryApproval: false,
            execute: base.execute
        )
    }
}

@MainActor
enum PersonalTodoToolService {
    static func execute(
        toolName: String,
        arguments: String,
        conversationId: String?,
        store: PersonalTodoStore = .shared,
        specialistBotStore: SpecialistBotStore = .shared
    ) -> String {
        let args = ChatToolCallParsing.jsonObject(arguments) ?? [:]
        switch toolName {
        case PersonalTodoToolCatalog.addToolName:
            return executeAdd(
                args: args,
                conversationId: conversationId,
                store: store,
                specialistBotStore: specialistBotStore
            )
        case PersonalTodoToolCatalog.completeToolName:
            return executeComplete(args: args, store: store)
        case PersonalTodoToolCatalog.listToolName:
            return executeList(args: args, store: store)
        default:
            return json([
                "ok": false,
                "error": "unknown_tool",
                "message": "未知的待办工具：\(toolName)",
            ])
        }
    }

    private static func executeAdd(
        args: [String: Any],
        conversationId: String?,
        store: PersonalTodoStore,
        specialistBotStore: SpecialistBotStore
    ) -> String {
        let title = (args["title"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else {
            return json([
                "ok": false,
                "error": "invalid_arguments",
                "message": "添加待办需要提供非空的清晰人话 title。",
            ])
        }
        let note = (args["note"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let rawKind = (args["kind"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let kind: PersonalTodoKind
        if let rawKind, !rawKind.isEmpty {
            guard let parsed = PersonalTodoKind.parse(rawKind) else {
                return json([
                    "ok": false,
                    "error": "invalid_kind",
                    "message": "kind 仅支持 todo、suggested 或 done。",
                ])
            }
            kind = parsed
        } else {
            kind = .todo
        }
        let resultSummary = ((args["result_summary"] as? String) ?? (args["resultSummary"] as? String) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let pinned = parseBool(args["pinned"]) ?? false

        let rawDueAt = args["due_at"] ?? args["dueAt"]
        let dueAtMs: Int64?
        if let rawDueAt, !(rawDueAt is NSNull) {
            guard let parsed = parseISO8601EpochMs(rawDueAt) else {
                return json([
                    "ok": false,
                    "error": "invalid_arguments",
                    "message": "due_at 必须是带时区的 ISO8601 时间（例如 2026-12-13T08:00:00+08:00）。",
                ])
            }
            dueAtMs = parsed
        } else {
            dueAtMs = nil
        }

        let rawRemindAt = args["remind_at"] ?? args["remindAt"]
        let remindAtMs: Int64?
        if let rawRemindAt, !(rawRemindAt is NSNull) {
            guard let parsed = parseISO8601EpochMs(rawRemindAt) else {
                return json([
                    "ok": false,
                    "error": "invalid_arguments",
                    "message": "remind_at 必须是带时区的 ISO8601 时间（例如 2026-12-12T21:30:00+08:00）。",
                ])
            }
            remindAtMs = parsed
        } else {
            remindAtMs = nil
        }

        let resolvedSourceLabel: String? = {
            if let bot = specialistBotStore.findByConversationId(conversationId) {
                return bot.name
            }
            return "主对话"
        }()

        do {
            let created = try store.add(
                title: title,
                note: note,
                kind: kind,
                resultSummary: resultSummary,
                pinned: pinned,
                dueAtMs: dueAtMs,
                remindAtMs: remindAtMs,
                conversationId: conversationId,
                sourceLabel: resolvedSourceLabel
            )
            return json([
                "ok": true,
                "status": created.isDoneBucket ? "recorded_done" : "added",
                "todo": toolDict(for: created),
            ])
        } catch {
            return json([
                "ok": false,
                "error": "storage_error",
                "message": error.localizedDescription,
            ])
        }
    }

    private static func executeComplete(
        args: [String: Any],
        store: PersonalTodoStore
    ) -> String {
        let id = (args["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfBlank
        let title = (args["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfBlank
        guard id != nil || title != nil else {
            return json([
                "ok": false,
                "error": "invalid_arguments",
                "message": "请提供待办的 id 或 title。",
            ])
        }
        let completed = parseBool(args["completed"]) ?? true
        let resultSummary = ((args["result_summary"] as? String) ?? (args["resultSummary"] as? String))?
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard let updated = store.completeByQuery(
            id: id,
            title: title,
            completed: completed,
            resultSummary: resultSummary
        ) else {
            return json([
                "ok": false,
                "error": "not_found",
                "message": "未找到匹配的待办事项，请先调用 todo_list 核对。",
            ])
        }

        return json([
            "ok": true,
            "status": updated.isDoneBucket ? "completed" : "reopened",
            "todo": toolDict(for: updated),
        ])
    }

    private static func executeList(
        args: [String: Any],
        store: PersonalTodoStore
    ) -> String {
        let includeCompleted = parseBool(args["include_completed"])
            ?? parseBool(args["includeCompleted"])
            ?? false
        let rawKind = (args["kind"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let kindFilter: PersonalTodoKind? = {
            guard let rawKind, !rawKind.isEmpty, rawKind != "all" else { return nil }
            return PersonalTodoKind.parse(rawKind)
        }()

        let all = store.list()
        let filtered = all
            .filter { item in
                switch kindFilter {
                case .todo:
                    return !item.isDoneBucket && item.kind == .todo
                case .suggested:
                    return !item.isDoneBucket && item.kind == .suggested
                case .done:
                    return item.isDoneBucket
                case nil:
                    return includeCompleted || !item.isDoneBucket
                }
            }
            .sorted { lhs, rhs in
                if lhs.pinned != rhs.pinned { return lhs.pinned && !rhs.pinned }
                return lhs.updatedAtMs > rhs.updatedAtMs
            }

        return json([
            "ok": true,
            "status": "ok",
            "active_todo_count": all.filter { !$0.isDoneBucket && $0.kind == .todo }.count,
            "suggested_count": all.filter { !$0.isDoneBucket && $0.kind == .suggested }.count,
            "completed_count": all.filter(\.isDoneBucket).count,
            "todos": filtered.map(toolDict(for:)),
        ])
    }

    fileprivate static func toolDict(for item: PersonalTodoItem) -> [String: Any] {
        var dict: [String: Any] = [
            "id": item.id,
            "title": item.title,
            "kind": item.isDoneBucket ? PersonalTodoKind.done.wireValue : item.kind.wireValue,
            "completed": item.isDoneBucket,
            "pinned": item.pinned,
            "created_at_ms": item.createdAtMs,
            "updated_at_ms": item.updatedAtMs,
        ]
        if !item.note.isEmpty { dict["note"] = item.note }
        if !item.resultSummary.isEmpty { dict["result_summary"] = item.resultSummary }
        if let completedAtMs = item.completedAtMs { dict["completed_at_ms"] = completedAtMs }
        if let dueAtMs = item.dueAtMs {
            dict["due_at_ms"] = dueAtMs
            dict["due_at"] = formatISO8601EpochMs(dueAtMs)
        }
        if let remindAtMs = item.remindAtMs {
            dict["remind_at_ms"] = remindAtMs
            dict["remind_at"] = formatISO8601EpochMs(remindAtMs)
        }
        if let sourceLabel = item.sourceLabel { dict["source_label"] = sourceLabel }
        return dict
    }

    private static func parseISO8601EpochMs(_ value: Any?) -> Int64? {
        guard let text = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else {
            return nil
        }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: text) {
            return Int64((date.timeIntervalSince1970 * 1_000).rounded())
        }
        let standard = ISO8601DateFormatter()
        standard.formatOptions = [.withInternetDateTime]
        if let date = standard.date(from: text) {
            return Int64((date.timeIntervalSince1970 * 1_000).rounded())
        }
        return nil
    }

    private static func formatISO8601EpochMs(_ ms: Int64) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: Date(timeIntervalSince1970: Double(ms) / 1_000))
    }

    private static func parseBool(_ value: Any?) -> Bool? {
        if let boolVal = value as? Bool { return boolVal }
        if let str = value as? String {
            let lower = str.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if lower == "true" { return true }
            if lower == "false" { return false }
        }
        return nil
    }

    private static func json(_ object: [String: Any]) -> String {
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(
                withJSONObject: object,
                options: [.sortedKeys, .withoutEscapingSlashes]
              ),
              let encoded = String(data: data, encoding: .utf8) else {
            return #"{"ok":false,"error":"encoding_failed"}"#
        }
        return encoded
    }
}

extension ChatToolRuntime {
    func manageData(_ action: String, _ args: Fields, _ pending: ChatPendingToolApproval,
                    todos: PersonalTodoStore = .shared, notes: AgentNotesStore = .shared,
                    bots: SpecialistBotStore = .shared, gateway: MacGatewayStore = .shared) async throws -> Fields {
        let result = try await performDataAction(action, args, pending, todos: todos, notes: notes, bots: bots, gateway: gateway)
        return IOSCredentialRedactor.redactToolPayload(result)
    }

    private func performDataAction(_ action: String, _ args: Fields, _ pending: ChatPendingToolApproval,
                                   todos: PersonalTodoStore, notes: AgentNotesStore,
                                   bots: SpecialistBotStore, gateway: MacGatewayStore) async throws -> Fields {
        let domain = args["domain"] as? String
        let id = (args["id"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let values = args["values"] as? Fields ?? [:]
        let source = args["source"] as? String ?? "local"
        let state = args["state"] as? String ?? "active"
        let unsupported: Fields = ["ok": false, "status": "unsupported"]
        let missing: Fields = ["ok": false, "status": "not_found"]
        let conversation = pending.conversationId?.toHexDashString()
        guard IOSMemoryToolExecutor.allowedAgentId(for: conversation, bots: bots) == "global" else {
            return ["ok": false, "status": "denied", "error": "请在主对话中管理个人数据"]
        }
        guard ["active","archived","all"].contains(state),
              args["values"] == nil || args["values"] is Fields,
              source == "local" || (domain == "note" && source == "cloud") || (domain == "inbox" && source == "intent"),
              !id.isEmpty || ["list","sync_now","sync_status","clear","clear_completed"].contains(action) else { return unsupported }
        func visible(_ archived: Bool) -> Bool { state == "all" || archived == (state == "archived") }
        func list(_ rows: [Fields]) -> Fields { ["ok": true, "items": rows, "count": rows.count] }
        func row(_ value: Fields) -> Fields { ["ok": true, "item": value] }
        func validate(_ allowed: Set<String>) throws {
            guard !values.isEmpty, Set(values.keys).isSubset(of: allowed) else { throw InvalidEdit("请核对 values 字段") }
            for (key, value) in values where key != "dueAtMs" && key != "remindAtMs" {
                guard value is String else { throw InvalidEdit("需要文本字段 \(key)") }
            }
        }
        switch domain {
        case "conversation": return try await manageConversation(action, args, pending)
        case "inbox": return try await manageInbox(action, args, pending)
        case "storyline": return try await manageStoryline(action, args, pending)
        case "schedule":
            if action == "list", let conversation, values.isEmpty {
                return list(try wakeScheduler.tasks(conversationID: conversation).map(IOSWakeToolExecutor.listItem))
            }
            return try await manageSchedule(action, args, pending)
        case "recipe": return try await manageRecipe(action, args, pending)
        case "artifact": return try await manageArtifact(action, args, pending)
        case "miniapp": return try await manageMiniApp(action, args, pending)
        case "device" where action == "unpair" || action == "revoke":
            return await managePairing(action, id: id, values: values, gateway: gateway)
        default: break
        }
        guard values.isEmpty || ["update", "rename", "set_model"].contains(action) else { return unsupported }
        switch domain {
        case "todo":
            func todoRow(_ item: PersonalTodoItem) -> Fields {
                var result = PersonalTodoToolService.toolDict(for: item)
                result["archived"] = item.archived
                return result
            }
            if action == "clear_completed" {
                guard args["id"] == nil, args["state"] == nil, values.isEmpty else { return unsupported }
                return ["ok": true, "cleared": try todos.clearCompletedAndPersist()]
            }
            if action == "list" { return list(todos.state.items.filter { visible($0.archived) }.map(todoRow)) }
            guard let current = todos.findById(id) else { return missing }
            let saved: PersonalTodoItem?
            switch action {
            case "update":
                try validate(["title","note","dueAtMs","remindAtMs"])
                func date(_ key: String) throws -> Int64?? {
                    guard let value = values[key] else { return nil }
                    if value is NSNull { return .some(nil) }
                    guard let ms = value as? Int64, ms > 0 else { throw InvalidEdit("需要毫秒时间戳或 null") }
                    return .some(ms)
                }
                saved = try todos.update(id: id, title: values["title"] as? String, note: values["note"] as? String,
                                         dueAtMs: date("dueAtMs"), remindAtMs: date("remindAtMs"))
            case "reopen": saved = current.isDoneBucket ? todos.setCompleted(id: id, completed: false) : current
            case "pin", "unpin": saved = try todos.update(id: id, pinned: action == "pin")
            case "archive", "unarchive": saved = try todos.update(id: id, archived: action == "archive")
            case "delete":
                guard todos.delete(id: id) != nil else { throw InvalidEdit("待办删除失败") }
                return ["ok": true, "deleted": id]
            default: return unsupported
            }
            guard let saved else { throw InvalidEdit("待办保存失败") }
            return row(todoRow(saved))
        case "note" where source == "cloud":
            let cloud = gateway.slot(for: .cloud)
            let events = (cloud.cloudDialogueEvents + cloud.cloudWallFollowupEvents).filter {
                $0.kind == .proactiveMessage && !$0.isLegacySilentNote
            }
            let cards = Dictionary(events.map { (MacGatewayStore.resolvedProactiveSignalKey(for: $0), $0) },
                                   uniquingKeysWith: { _, last in last })
            func card(_ key: String, _ event: MacGatewayCloudDialogueEvent) -> Fields {
                ["id": key, "source": "cloud", "title": event.proactive?.title ?? "", "body": event.text,
                 "read": notes.state.readCloudSignalSet.contains(key),
                 "archived": notes.state.archivedCloudSignalSet.contains(key), "pinned": notes.state.pinnedCloudSignalSet.contains(key)]
            }
            if action == "list" {
                return list(cards.filter { visible(notes.state.archivedCloudSignalSet.contains($0.key)) }.map { card($0.key, $0.value) })
            }
            guard let event = cards[id] else { return missing }
            switch action {
            case "read": break
            case "mark_read": try notes.setCloudState(id: id, read: true)
            case "pin", "unpin": try notes.setCloudState(id: id, pinned: action == "pin")
            case "archive", "unarchive": try notes.setCloudState(id: id, archived: action == "archive")
            default: return unsupported
            }
            return row(card(id, event))
        case "note":
            func noteRow(_ item: AgentNoteItem) -> Fields {
                ["id": item.id, "source": "local", "title": item.title, "body": item.body,
                 "read": item.read, "archived": item.archived, "pinned": item.pinned]
            }
            if action == "list" { return list(notes.state.notes.filter { visible($0.archived) }.map(noteRow)) }
            if action == "clear" {
                guard id.isEmpty, args["state"] == nil else { return unsupported }
                return ["ok": true, "cleared": try notes.clearLocalNotes()]
            }
            let saved: AgentNoteItem?
            switch action {
            case "read": saved = notes.findById(id)
            case "mark_read": saved = try notes.update(id: id, read: true)
            case "update":
                try validate(["title","body"])
                saved = try notes.update(id: id, title: values["title"] as? String, body: values["body"] as? String)
            case "pin", "unpin": saved = try notes.update(id: id, pinned: action == "pin")
            case "archive", "unarchive": saved = try notes.update(id: id, archived: action == "archive")
            default: return unsupported
            }
            guard let saved else { return missing }
            return row(noteRow(saved))
        case "bot":
            func botRow(_ item: SpecialistBot) -> Fields {
                ["id": item.id, "name": item.name, "tagline": item.tagline, "model_id": item.modelID ?? "",
                 "hasCustomAvatar": item.avatarFileName != nil, "pinned": item.pinned, "archived": item.archived]
            }
            if action == "list" { return list(bots.bots.filter { visible($0.archived) }.map(botRow)) }
            guard let bot = bots.findById(id) else { return missing }
            switch action {
            case "update", "rename":
                try validate(action == "rename" ? ["name"] : ["name","instructions","avatarEmoji","avatarPath","tagline"])
                try await Self.writePersona(values, id: bot.id, deleting: false, bots: bots,
                                            workspace: workspaceStore, soul: agentSoulStore ?? .shared,
                                            canReadWorkspace: isToolCapabilityEnabledNow("workspace_file_read", policy: pending.executionPolicy))
            case "set_model":
                try validate(["model_id"])
                guard let model = values["model_id"] as? String, model.isEmpty ||
                        VoiceChatTarget.resolve(in: sharedSettings.snapshot, selectedID: model)?.model.id.toHexDashString()
                            .caseInsensitiveCompare(model) == .orderedSame else { throw InvalidEdit("模型未配置或不可用") }
                _ = try bots.setState(id: bot.id, modelID: model)
            case "pin", "unpin": _ = try bots.setState(id: bot.id, pinned: action == "pin")
            case "archive", "unarchive": _ = try bots.setState(id: bot.id, archived: action == "archive")
            case "delete":
                guard try bots.delete(id: bot.id) != nil else { return missing }
                return ["ok": true, "deleted": bot.id]
            default: return unsupported
            }
            guard let saved = bots.findById(id) else { return missing }
            return row(botRow(saved))
        case "device":
            let cloud = gateway.slot(for: .cloud)
            if action == "sync_status" {
                return ["ok": true, "paired": cloud.connection != nil, "syncing": cloud.isSyncingUnifiedData,
                        "memory": cloud.isCloudMemorySyncEnabled, "fullMemory": cloud.cloudFullMemorySyncEnabled,
                        "chat": cloud.cloudChatSyncEnabled, "lastSync": cloud.lastUnifiedSyncSummary ?? "",
                        "localConsent": cloud.localSharingFlags,
                        "cloudDeviceId": cloud.connection?.deviceId ?? "", "macDeviceId": cloud.macSlot?.connection?.deviceId ?? ""]
            }
            guard let client = cloud.client else { return ["ok": false, "status": "requires_user_action", "error": "请先配对云端"] }
            switch action {
            case "list":
                let devices = try await client.fetchDeviceCapabilitiesWithPeerDirect().snapshots
                guard cloud.client === client else { throw InvalidEdit("云端已切换") }
                return list(devices.map { ["id": $0.deviceId, "name": $0.deviceName, "platform": $0.platform, "live": $0.live] })
            case "rename":
                try validate(["name"])
                let result = await cloud.renameDevice(deviceId: id, name: values["name"] as? String ?? "")
                guard result.ok else { throw InvalidEdit(result.errorMessage ?? "改名失败") }
                return ["ok": true, "id": result.deviceId, "name": result.name ?? ""]
            case "sync_now":
                guard !cloud.isSyncingUnifiedData else { return ["ok": false, "status": "pending"] }
                await cloud.syncAllCrossDeviceData()
                guard cloud.client === client else { throw InvalidEdit("云端已切换") }
                return ["ok": cloud.notice?.isError == false, "summary": cloud.lastUnifiedSyncSummary ?? ""]
            default: return unsupported
            }
        default: return unsupported
        }
    }
}

extension ChatToolRuntime {
    private func managePairing(_ action: String, id: String, values: Fields, gateway: MacGatewayStore) async -> Fields {
        let unsupported: Fields = ["ok": false, "status": "unsupported"]
        if action == "revoke" {
            // Mailbox consents belong to this phone. A peer id cannot revoke another phone's OS permissions.
            let cloud = gateway.slot(for: .cloud)
            guard id == "local", values.count == 1, let scope = values["scope"] as? String,
                  let before = cloud.localSharingFlags[scope] else { return unsupported }
            if before { cloud.revokeLocalSharing(scope) }
            guard cloud.localSharingFlags[scope] == false else { return ["ok": false, "status": "failed"] }
            return ["ok": true, "scope": scope, "before": before, "after": false]
        }
        guard values.count == 1, let raw = values["role"] as? String,
              let role = MacGatewayEndpointRole(rawValue: raw) else { return unsupported }
        let slot = gateway.slot(for: role)
        guard slot.endpointRole == role, slot.connection?.deviceId == id else {
            return ["ok": false, "status": "not_found"]
        }
        guard !slot.isBusy else { return ["ok": false, "status": "busy"] }
        await slot.unpair()
        guard slot.connection == nil else { return ["ok": false, "status": "conflict"] }
        if let notice = slot.notice {
            return ["ok": false, "status": "local_only", "paired": false, "error": notice.text]
        }
        return ["ok": true, "paired": false, "role": raw]
    }
}

// Mirror the combined switches in IOSLocalDevicePermissionsTabView. Disabling live calls
// alone would leave the corresponding periodic summary enabled.
private extension MacGatewayStore {
    var localSharingFlags: [String: Bool] {
        var flags = deviceToolConsent.consentMap
        flags["deviceStatus"] = deviceToolConsent.deviceStatus || shareLiveDevicePresenceEnabled
        flags["calendar"] = deviceToolConsent.calendar || shareCalendarUpcomingEnabled
        flags["reminders"] = deviceToolConsent.reminders || shareRemindersDueEnabled
        flags["workspaceArtifacts"] = shareWorkspaceArtifactsEnabled
        return flags
    }

    func revokeLocalSharing(_ scope: String) {
        switch scope {
        case "deviceStatus":
            deviceToolConsent.deviceStatus = false
            setShareLiveDevicePresence(false)
        case "calendar":
            deviceToolConsent.calendar = false
            setShareCalendarUpcoming(false)
        case "reminders":
            deviceToolConsent.reminders = false
            setShareRemindersDue(false)
        case "workspaceArtifacts": setShareWorkspaceArtifacts(false)
        case "clipboard": deviceToolConsent.clipboard = false
        case "mediaBridge": deviceToolConsent.mediaBridge = false
        case "health": deviceToolConsent.health = false
        case "miniApps": deviceToolConsent.miniApps = false
        case "block_run": deviceToolConsent.blocks = false
        case "screen.snapshot": deviceToolConsent.screenSnapshot = false
        default: break
        }
    }
}
