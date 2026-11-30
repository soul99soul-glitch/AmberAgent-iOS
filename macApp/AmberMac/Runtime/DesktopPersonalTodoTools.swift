import Foundation

/// Resident, approval-free local tools (`todo_add`, `todo_complete`, `todo_list`) letting the agent
/// maintain the user's Tasks action inbox and recent recap with clean human-readable titles.
enum DesktopPersonalTodoTools {
    static let addToolName = "todo_add"
    static let completeToolName = "todo_complete"
    static let listToolName = "todo_list"

    static let allToolNames: Set<String> = [addToolName, completeToolName, listToolName]

    static let systemGuidance = """
    Tasks inbox & recap (`todo_add` / `todo_complete` / `todo_list`):
    - Use distilled, natural human-readable titles (never raw placeholders or IDs).
    - Record with `todo_add(kind="todo")` when the user delegates a concrete task or asks to track/follow up on something; call `todo_complete(..., result_summary=...)` once finished.
    - When you finish a substantial multi-step task directly in chat, you may file a brief recap via `todo_add(kind="done", title=..., result_summary=...)`.
    - When you spot a genuinely overlooked follow-up or high-value next action from conversation or memory, surface it via `todo_add(kind="suggested", title=..., note=...)`.
    - Never record casual chit-chat or trivial greetings.
    """

    static let addDeclaration = DesktopToolDeclaration(
        name: addToolName,
        description: "Record a clear, human-readable item in the user's Tasks inbox: a delegated/pending to-do (kind=\"todo\"), an overlooked follow-up or proactive suggestion (kind=\"suggested\"), or a newly completed substantial task for recap (kind=\"done\" with result_summary). Approval-free.",
        parametersJSON: #"{"type":"object","properties":{"title":{"type":"string","description":"Concise, human-readable summary title (e.g. 核对 GTA VI 发售日并整理历代发售表). Never use raw placeholders like 生成回复 or UUIDs."},"note":{"type":"string","description":"Optional short context, key details, or why this suggestion is worth doing."},"kind":{"type":"string","enum":["todo","suggested","done"],"description":"Item bucket: \"todo\" (default, active task), \"suggested\" (overlooked follow-up or worthwhile next action), or \"done\" (substantial task just completed, filed into recent recap)."},"result_summary":{"type":"string","description":"Optional one-line outcome summary when kind=\"done\" so the user can recall what was accomplished at a glance."},"resultSummary":{"type":"string","description":"Alias of result_summary."},"pinned":{"type":"boolean","description":"Optional. Pin urgent or high-priority items to the top. Defaults to false."}},"required":["title"],"additionalProperties":false}"#,
        needsApproval: false
    )

    static let completeDeclaration = DesktopToolDeclaration(
        name: completeToolName,
        description: "Mark an existing to-do item as completed (with an optional one-line result_summary for recap) or reopen it by setting completed=false. Approval-free.",
        parametersJSON: #"{"type":"object","properties":{"id":{"type":"string","description":"Exact todo id returned by todo_add or todo_list."},"title":{"type":"string","description":"Todo title (exact or keyword match) when id is not handy."},"completed":{"type":"boolean","description":"Defaults to true. Set false to reopen a completed item."},"result_summary":{"type":"string","description":"Optional concise outcome summary shown in the recent recap."},"resultSummary":{"type":"string","description":"Alias of result_summary."}},"additionalProperties":false}"#,
        needsApproval: false
    )

    static let listDeclaration = DesktopToolDeclaration(
        name: listToolName,
        description: "List items in the user's Tasks inbox (active to-dos, suggestions, and optionally recently completed recap items). Read-only, approval-free.",
        parametersJSON: #"{"type":"object","properties":{"include_completed":{"type":"boolean","description":"Optional. Include completed recap items. Defaults to false."},"includeCompleted":{"type":"boolean","description":"Alias of include_completed."},"kind":{"type":"string","description":"Optional filter: \"todo\", \"suggested\", \"done\", or \"all\"."}},"additionalProperties":false}"#,
        needsApproval: false
    )

    static let declarations: [DesktopToolDeclaration] = [
        addDeclaration,
        completeDeclaration,
        listDeclaration,
    ]

    @MainActor
    static func execute(
        name: String,
        arguments: [String: Any],
        store: DesktopPersonalTodoStore,
        conversationID: UUID? = nil,
        sourceLabel: String? = nil
    ) -> String {
        switch name {
        case addToolName:
            return executeAdd(arguments: arguments, store: store, conversationID: conversationID, sourceLabel: sourceLabel)
        case completeToolName:
            return executeComplete(arguments: arguments, store: store)
        case listToolName:
            return executeList(arguments: arguments, store: store)
        default:
            return encodeJSON(["ok": false, "error": "unknown_tool", "message": "未知的待办工具。"])
        }
    }

    @MainActor
    private static func executeAdd(
        arguments: [String: Any],
        store: DesktopPersonalTodoStore,
        conversationID: UUID?,
        sourceLabel: String?
    ) -> String {
        let title = (arguments["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !title.isEmpty else {
            return encodeJSON([
                "ok": false,
                "error": "invalid_arguments",
                "message": "添加待办需要提供非空的清晰人话 title。"
            ])
        }
        let note = (arguments["note"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let rawKind = (arguments["kind"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let kind: DesktopPersonalTodoKind
        if let rawKind, !rawKind.isEmpty {
            guard let parsed = DesktopPersonalTodoKind.parse(rawKind) else {
                return encodeJSON([
                    "ok": false,
                    "error": "invalid_kind",
                    "message": "kind 仅支持 todo、suggested 或 done。"
                ])
            }
            kind = parsed
        } else {
            kind = .todo
        }
        let resultSummary = ((arguments["result_summary"] as? String) ?? (arguments["resultSummary"] as? String) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let pinned = parseBool(arguments["pinned"]) ?? false

        do {
            let created = try store.add(
                title: title,
                note: note,
                kind: kind,
                resultSummary: resultSummary,
                pinned: pinned,
                conversationId: conversationID?.uuidString.lowercased(),
                sourceLabel: sourceLabel?.trimmingCharacters(in: .whitespacesAndNewlines)
            )
            return encodeJSON([
                "ok": true,
                "status": created.isDoneBucket ? "recorded_done" : "added",
                "todo": toolDict(for: created)
            ])
        } catch {
            return encodeJSON([
                "ok": false,
                "error": "storage_error",
                "message": error.localizedDescription
            ])
        }
    }

    @MainActor
    private static func executeComplete(
        arguments: [String: Any],
        store: DesktopPersonalTodoStore
    ) -> String {
        let id = (arguments["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = (arguments["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanId = (id?.isEmpty == false) ? id : nil
        let cleanTitle = (title?.isEmpty == false) ? title : nil
        guard cleanId != nil || cleanTitle != nil else {
            return encodeJSON([
                "ok": false,
                "error": "invalid_arguments",
                "message": "请提供待办的 id 或 title。"
            ])
        }
        let completed = parseBool(arguments["completed"]) ?? true
        let resultSummary = ((arguments["result_summary"] as? String) ?? (arguments["resultSummary"] as? String))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }

        do {
            guard let updated = try store.completeByQuery(
                id: cleanId,
                title: cleanTitle,
                completed: completed,
                resultSummary: resultSummary
            ) else {
                return encodeJSON([
                    "ok": false,
                    "error": "not_found",
                    "message": "未找到匹配的待办事项，请先调用 todo_list 核对。"
                ])
            }
            return encodeJSON([
                "ok": true,
                "status": updated.isDoneBucket ? "completed" : "reopened",
                "todo": toolDict(for: updated)
            ])
        } catch {
            return encodeJSON([
                "ok": false,
                "error": "storage_error",
                "message": error.localizedDescription
            ])
        }
    }

    @MainActor
    private static func executeList(
        arguments: [String: Any],
        store: DesktopPersonalTodoStore
    ) -> String {
        let includeCompleted = parseBool(arguments["include_completed"])
            ?? parseBool(arguments["includeCompleted"])
            ?? false
        let rawKind = (arguments["kind"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let kindFilter: DesktopPersonalTodoKind? = (rawKind != nil && !rawKind!.isEmpty && rawKind != "all")
            ? DesktopPersonalTodoKind.parse(rawKind)
            : nil

        let all = store.list()
        let filtered = all.filter { item in
            switch kindFilter {
            case .todo: return !item.isDoneBucket && item.kind == .todo
            case .suggested: return !item.isDoneBucket && item.kind == .suggested
            case .done: return item.isDoneBucket
            case nil: return includeCompleted || !item.isDoneBucket
            }
        }.sorted { lhs, rhs in
            if lhs.pinned != rhs.pinned { return lhs.pinned && !rhs.pinned }
            return lhs.updatedAtMs > rhs.updatedAtMs
        }

        return encodeJSON([
            "ok": true,
            "status": "ok",
            "active_todo_count": all.filter { !$0.isDoneBucket && $0.kind == .todo }.count,
            "suggested_count": all.filter { !$0.isDoneBucket && $0.kind == .suggested }.count,
            "completed_count": all.filter(\.isDoneBucket).count,
            "todos": filtered.map(toolDict(for:))
        ])
    }

    private static func toolDict(for item: DesktopPersonalTodoItem) -> [String: Any] {
        var dict: [String: Any] = [
            "id": item.id,
            "title": item.title,
            "kind": item.isDoneBucket ? DesktopPersonalTodoKind.done.wireValue : item.kind.wireValue,
            "completed": item.isDoneBucket,
            "pinned": item.pinned,
            "created_at_ms": item.createdAtMs,
            "updated_at_ms": item.updatedAtMs
        ]
        if !item.note.isEmpty { dict["note"] = item.note }
        if !item.resultSummary.isEmpty { dict["result_summary"] = item.resultSummary }
        if let completedAtMs = item.completedAtMs { dict["completed_at_ms"] = completedAtMs }
        if let sourceLabel = item.sourceLabel, !sourceLabel.isEmpty { dict["source_label"] = sourceLabel }
        return dict
    }

    private static func parseBool(_ raw: Any?) -> Bool? {
        if let value = raw as? Bool { return value }
        if let text = raw as? String {
            let lower = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if lower == "true" { return true }
            if lower == "false" { return false }
        }
        return nil
    }

    private static func encodeJSON(_ object: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else {
            return #"{"ok":false,"error":"encoding_error"}"#
        }
        return String(decoding: data, as: UTF8.self)
    }
}
