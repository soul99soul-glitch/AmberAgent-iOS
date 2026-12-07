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

    private static func toolDict(for item: PersonalTodoItem) -> [String: Any] {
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
