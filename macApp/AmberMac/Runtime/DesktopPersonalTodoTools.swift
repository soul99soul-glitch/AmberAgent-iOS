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
    - Use `todo_add(kind="todo", user_request=...)` only for an explicit assignment or tracking request. Quote the relevant instruction verbatim from this user turn. Otherwise use suggested (the default). Call `todo_complete(..., result_summary=...)` once finished.
    - When you finish a substantial multi-step task directly in chat, you may file a brief recap via `todo_add(kind="done", title=..., result_summary=...)`.
    - When you spot a genuinely overlooked follow-up or high-value next action from conversation or memory, surface it via `todo_add(kind="suggested", title=..., note=...)`.
    - Never record casual chit-chat or trivial greetings.
    """

    static let addDeclaration = DesktopToolDeclaration(
        name: addToolName,
        description: "Record a suggestion by default, a directly assigned task with its user_request quote (kind=\"todo\"), an overlooked follow-up or proactive suggestion (kind=\"suggested\"), or a newly completed substantial task for recap (kind=\"done\" with result_summary). Approval-free.",
        parametersJSON: #"{"type":"object","properties":{"title":{"type":"string","description":"Concise, human-readable summary title (e.g. 核对 GTA VI 发售日并整理历代发售表). Never use raw placeholders like 生成回复 or UUIDs."},"note":{"type":"string","description":"Optional short context, key details, or why this suggestion is worth doing."},"kind":{"type":"string","enum":["todo","suggested","done"],"description":"Item bucket: \"todo\" (requires a matching user_request), \"suggested\" (default, an overlooked follow-up or worthwhile next action), or \"done\" (substantial task just completed, filed into recent recap)."},"user_request":{"type":"string","description":"For kind=todo, quote only the explicit assignment from the current user message. Missing or unmatched requests are filed as suggestions."},"result_summary":{"type":"string","description":"Optional one-line outcome summary when kind=\"done\" so the user can recall what was accomplished at a glance."},"resultSummary":{"type":"string","description":"Alias of result_summary."},"pinned":{"type":"boolean","description":"Optional. Pin urgent or high-priority items to the top. Defaults to false."}},"required":["title"],"additionalProperties":false}"#,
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
        sourceLabel: String? = nil,
        userText: String? = nil
    ) -> String {
        switch name {
        case addToolName:
            return executeAdd(arguments: arguments, store: store, conversationID: conversationID, sourceLabel: sourceLabel, userText: userText)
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
        sourceLabel: String?,
        userText: String?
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
        let requestedKind: DesktopPersonalTodoKind
        if let rawKind, !rawKind.isEmpty {
            guard let parsed = DesktopPersonalTodoKind.parse(rawKind) else {
                return encodeJSON([
                    "ok": false,
                    "error": "invalid_kind",
                    "message": "kind 仅支持 todo、suggested 或 done。"
                ])
            }
            requestedKind = parsed
        } else {
            requestedKind = .suggested
        }
        let quote = (arguments["user_request"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let assigned = !quote.isEmpty && userText?.contains(quote) == true
        let kind = requestedKind == .todo && !assigned ? .suggested : requestedKind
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
        return dict.mapValues { value in
            guard let field = value as? String else { return value }
            return DesktopMacDialogueCoordinator.redact(field)
        }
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

@MainActor extension DesktopWorkspace {
    /// Main-assistant entry. The tool dispatcher handles approval before calling this layer.
    func manageCoreData(domain: String, action: String, arguments: [String: Any]) async throws -> [String: Any] {
        let id = (arguments["id"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let values = arguments["values"] as? [String: Any] ?? [:]
        let state = arguments["state"] as? String ?? "active"
        let limit = min(100, max(1, arguments["limit"] as? Int ?? 50))
        let invalid: [String: Any] = ["ok": false, "status": "invalid_request"]
        let missing: [String: Any] = ["ok": false, "status": "not_found"]
        let unsupported: [String: Any] = ["ok": false, "status": "unsupported"]
        guard ["active", "archived", "all"].contains(state),
              arguments["values"] == nil || arguments["values"] is [String: Any] else { return invalid }
        if !["list", "sync_now", "sync_status", "clear", "clear_completed"].contains(action), id.isEmpty { return invalid }
        if !["list", "read", "sync_status"].contains(action), isStorageReadOnlyLegacyFallback {
            throw DesktopRuntimeError.message(Self.readOnlyMessage)
        }
        func include(_ archived: Bool) -> Bool { state == "all" || (state == "archived") == archived }
        func items(_ rows: [[String: Any]]) -> [String: Any] {
            ["ok": true, "status": "ok", "items": Array(rows.prefix(limit)), "total": rows.count]
        }
        func receipt(_ row: [String: Any], _ changed: Bool) -> [String: Any] {
            ["ok": true, "status": action == "read" ? "ok" : (changed ? "updated" : "unchanged"), "item": row]
        }
        func strings(_ allowed: Set<String>) -> Bool {
            !values.isEmpty && values.allSatisfy { allowed.contains($0.key) && $0.value is String }
        }
        switch domain {
        case "todo":
            func row(_ item: DesktopPersonalTodoItem) -> [String: Any] {
                ["id": item.id, "title": DesktopMacDialogueCoordinator.redact(item.title),
                 "note": DesktopMacDialogueCoordinator.redact(item.note), "kind": item.kind.rawValue,
                 "completed": item.isDoneBucket, "archived": item.archived, "pinned": item.pinned]
            }
            if action == "list" { return items(personalTodos.state.items.filter { include($0.archived) }.map(row)) }
            if action == "clear_completed" {
                guard id.isEmpty, values.isEmpty, let ids = arguments["ids"] as? [String],
                      (1...50).contains(ids.count), Set(ids).count == ids.count,
                      ids.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
                else { return invalid }
                let count = try personalTodos.clearCompleted(personalIDs: Set(ids))
                return ["ok": true, "status": count == 0 ? "unchanged" : "deleted", "count": count]
            }
            guard let old = personalTodos.findById(id) else { return missing }
            switch action {
            case "read": break
            case "update":
                guard strings(["title", "note"]) else { return invalid }
                _ = try personalTodos.update(id: id, title: values["title"] as? String, note: values["note"] as? String)
            case "archive", "unarchive": _ = try personalTodos.update(id: id, archived: action == "archive")
            case "reopen": _ = try personalTodos.update(id: id, reopen: true)
            case "pin", "unpin":
                if old.pinned != (action == "pin") { _ = try personalTodos.togglePinned(id: id) }
            case "delete":
                _ = try personalTodos.delete(id: id)
                return ["ok": true, "id": id, "status": "deleted"]
            default: return unsupported
            }
            guard let current = personalTodos.findById(id) else { return missing }
            return receipt(row(current), current != old)

        case "bot":
            func row(_ bot: DesktopSpecialistBot) -> [String: Any] {
                ["id": bot.id, "name": DesktopMacDialogueCoordinator.redact(bot.name),
                 "tagline": DesktopMacDialogueCoordinator.redact(bot.tagline), "pinned": bot.pinned,
                 "archived": bot.archived, "modelId": bot.modelID?.uuidString ?? "", "hasAvatar": bot.avatarAsset != nil]
            }
            if action == "list" { return items(specialistBots.bots.filter { include($0.archived) }.map(row)) }
            guard let old = specialistBots.find(id: id) else { return missing }
            switch action {
            case "read": break
            case "rename", "update":
                guard strings(action == "rename" ? ["name"] : ["name", "tagline", "rolePrompt", "avatarEmoji"]) else { return invalid }
                try updateSpecialistBot(id: id, name: values["name"] as? String, avatarEmoji: values["avatarEmoji"] as? String,
                                        tagline: values["tagline"] as? String, rolePrompt: values["rolePrompt"] as? String)
            case "set_model":
                guard values.count == 1, let raw = (values["modelId"] ?? values["model_id"]) as? String else { return invalid }
                let model = UUID(uuidString: raw)
                if !raw.isEmpty {
                    guard let model, settings.configuration(forModelID: model) != nil else { return missing }
                }
                try specialistBots.update(id: id, modelID: model, clearModel: raw.isEmpty)
            case "pin", "unpin": try specialistBots.update(id: id, pinned: action == "pin")
            case "archive", "unarchive":
                if action == "archive", isConversationGenerating(old.conversationID) || hasBackgroundWriter(old.conversationID)
                    || !(botDispatchQueues[old.conversationID]?.isEmpty ?? true) {
                    return ["ok": false, "status": "busy"]
                }
                try specialistBots.update(id: id, archived: action == "archive")
                if action == "archive", selectedID == old.conversationID { selectMainConversation() }
            case "delete":
                try deleteSpecialistBot(id: id)
                await persistence?.value
                guard specialistBots.find(id: id) == nil else { return ["ok": false, "status": "failed"] }
                return ["ok": true, "id": id, "status": "deleted"]
            default: return unsupported
            }
            guard let current = specialistBots.find(id: id) else { return missing }
            return receipt(row(current), current != old)

        case "note":
            let source = arguments["source"] as? String ?? (id.hasPrefix("cloud:") ? "cloud" : (id.isEmpty ? "all" : "local"))
            guard ["cloud", "local", "all"].contains(source) else { return invalid }
            func row(_ n: DesktopAgentNoteItem) -> [String: Any] {
                var result: [String: Any] = ["id": n.id, "source": "local", "title": DesktopMacDialogueCoordinator.redact(n.title),
                                              "read": n.read, "pinned": n.pinned, "archived": n.archived]
                if action == "read" { result["body"] = DesktopMacDialogueCoordinator.redact(n.body) }
                return result
            }
            func cloudRow(_ n: DesktopNotesWallEntry) -> [String: Any] {
                var result: [String: Any] = ["id": n.id, "source": "cloud", "title": DesktopMacDialogueCoordinator.redact(n.title),
                                              "read": n.read, "pinned": n.pinned, "archived": false]
                if action == "read" { result["body"] = DesktopMacDialogueCoordinator.redact(n.body) }
                return result
            }
            let entries = notesWallProjection().entries
            if action == "list" {
                var rows = source == "cloud" ? [] : agentNotes.state.notes.filter { include($0.archived) }.map(row)
                if source != "local", include(false) { rows += entries.filter(\.isCloudCard).map(cloudRow) }
                return items(rows)
            }
            if action == "clear" {
                guard id.isEmpty, values.isEmpty, let ids = arguments["ids"] as? [String],
                      (1...50).contains(ids.count), Set(ids).count == ids.count,
                      ids.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
                else { return invalid }
                var selected: [DesktopNotesWallEntry] = []
                for key in ids {
                    let matches = entries.filter {
                        (source == "all" || $0.isCloudCard == (source == "cloud")) &&
                            ($0.id == key || ($0.rawId == key && (!$0.isCloudCard || source == "cloud")))
                    }
                    guard matches.count == 1, let entry = matches.first else { return missing }
                    selected.append(entry)
                }
                guard Set(selected.map(\.id)).count == ids.count else { return invalid }
                let cloudIDs = Set(selected.filter(\.isCloudCard).map(\.rawId))
                let store = cloudIDs.isEmpty ? nil : cloudSelf
                let gateway = store?.connection?.gatewayId
                if !cloudIDs.isEmpty {
                    guard let store, let gateway else { return ["ok": false, "status": "not_connected"] }
                    try agentNotes.migrateDismissals(gateway: gateway, cards: store.proactiveCards)
                }
                try agentNotes.archiveEntries(selected, gateway: gateway)
                await store?.syncNoteArchives()
                let pending = gateway.flatMap { agentNotes.state.pendingDismissals?[$0]?.intersection(cloudIDs).count } ?? 0
                return ["ok": true, "status": pending > 0 ? "pending" : "archived", "localCount": ids.count - cloudIDs.count,
                        "cloudCount": cloudIDs.count, "pending": pending]
            }
            if source == "cloud" {
                guard !["unarchive", "update"].contains(action) else { return unsupported }
                guard let old = entries.first(where: { $0.isCloudCard && ($0.id == id || $0.rawId == id) }) else { return missing }
                let key = old.rawId
                switch action {
                case "read": break
                case "mark_read": try agentNotes.markCloudCardRead(signalId: key)
                case "pin", "unpin":
                    if old.pinned != (action == "pin") {
                        try agentNotes.toggleCloudCardPinned(signalId: key, cloudPinned: old.cloudCard?.pinned == true)
                    }
                case "archive":
                    guard let cloudSelf, let gateway = cloudSelf.connection?.gatewayId else { return ["ok": false, "status": "not_connected"] }
                    try agentNotes.migrateDismissals(gateway: gateway, cards: cloudSelf.proactiveCards)
                    try agentNotes.archiveEntries([old], gateway: gateway)
                    await cloudSelf.syncNoteArchives()
                    let queued = agentNotes.state.pendingDismissals?[gateway]?.contains(key) == true
                    return ["ok": true, "status": queued ? "pending" : "archived", "id": old.id, "source": "cloud"]
                default: return unsupported
                }
                guard let current = notesWallProjection().findById(old.id) else { return missing }
                return receipt(cloudRow(current), current != old)
            }
            guard source == "local", let old = agentNotes.findById(id) else { return missing }
            switch action {
            case "read": break
            case "mark_read": try agentNotes.markRead(id: id)
            case "pin", "unpin":
                guard !old.archived else { return ["ok": false, "status": "archived"] }
                if old.pinned != (action == "pin") { try agentNotes.togglePinned(id: id) }
            case "archive": try agentNotes.archive(id: id)
            case "unarchive": try agentNotes.update(id: id, restore: true)
            case "update":
                guard strings(["title", "body"]) else { return invalid }
                try agentNotes.update(id: id, title: values["title"] as? String, body: values["body"] as? String)
            default: return unsupported
            }
            guard let current = agentNotes.findById(id) else { return missing }
            return receipt(row(current), current != old)

        case "device":
            let source = arguments["source"] as? String ?? "cloud"
            if source == "gateway" {
                guard let gateway else { return unsupported }
                switch action {
                case "list":
                    return items(try gateway.pairedDevices().map {
                        ["id": $0.id, "name": DesktopMacDialogueCoordinator.redact($0.name), "source": "gateway"]
                    })
                case "revoke":
                    guard try gateway.revokeDevice(id: id) else { return missing }
                    return ["ok": true, "status": "revoked", "id": id, "source": source]
                default: return unsupported
                }
            }
            guard source == "cloud", let store = cloudSelf else { return unsupported }
            switch action {
            case "unpair", "unbind":
                guard store.connection?.deviceId == id else { return unsupported }
                guard !store.isBusy else { return ["ok": false, "status": "busy"] }
                let reached = await store.unpair()
                let cleaned = store.credentialCleanupError == nil
                return ["ok": reached && cleaned && store.connection == nil,
                        "status": !cleaned ? "cleanup_pending" : reached ? "unpaired" : "local_only",
                        "id": id, "cloudConfirmed": reached, "paired": store.connection != nil]
            case "list":
                await store.refreshPairedDevicesCapabilities()
                let rows = store.pairedDeviceListEntries.map { d -> [String: Any] in
                    ["id": d.deviceId, "name": DesktopMacDialogueCoordinator.redact(d.name), "platform": d.platform,
                     "online": d.online, "status": d.statusDisplayText, "local": store.connection?.deviceId == d.deviceId]
                }
                var reply = items(rows)
                if store.deviceListState != .loaded {
                    reply["ok"] = false
                    reply["status"] = store.activeCloudClient == nil ? "not_connected" : "unavailable"
                }
                return reply
            case "rename":
                guard strings(["name"]), let name = values["name"] as? String else { return invalid }
                let result = await store.renameDevice(deviceId: id, name: name)
                guard result.ok, let updated = result.name else { return ["ok": false, "status": "failed"] }
                return ["ok": true, "id": id, "status": "updated", "name": DesktopMacDialogueCoordinator.redact(updated)]
            case "sync_status", "sync_now":
                if action == "sync_now" {
                    guard let client = store.activeCloudClient else { return ["ok": false, "status": "not_connected"] }
                    guard !store.isSyncingUnifiedData else { return ["ok": false, "status": "busy"] }
                    let before = store.lastUnifiedSyncAt
                    await store.syncAllCrossDeviceData()
                    guard store.activeCloudClient === client, before != store.lastUnifiedSyncAt else {
                        return ["ok": false, "status": "failed"]
                    }
                }
                let failed = action == "sync_now" && store.notice?.isError != false
                return ["ok": !failed, "status": failed ? "failed" : "ok", "paired": store.connection != nil,
                        "syncing": store.isSyncingUnifiedData, "lastSync": store.lastUnifiedSyncAt?.ISO8601Format() ?? "",
                        "summary": store.lastUnifiedSyncSummary ?? "", "memory": store.hasAnyMemorySyncEnabled]
            default: return unsupported
            }
        default: return unsupported
        }
    }
}
