import Foundation
@preconcurrency import Shared

enum IOSEditableTool {
    typealias Object = [String: Any]
    typealias Composer = @MainActor (Object, String) throws -> Object
    struct Invalid: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }
    static let names: Set<String> = ["mcp_manage", "app_config", "composer_draft", "data_manage"]
    static func capability(_ name: String) -> String {
        IOSCapabilityRegistry.capability(forToolName: name)?.id ?? name
    }
    static var declarations: [Tool] {
        func declaration(_ name: String, _ description: String, _ schema: String) -> Tool {
            IosToolExposureBridgeKt.createDynamicWorkflowToolDeclaration(
                toolId: name, version: "1", description: description, inputsJson: schema, effectClass: "sideEffect")
        }
        return [
            declaration("mcp_manage", "管理本机 MCP。按 name 局部修改 URL、认证头或启用状态，省略字段保留。自动重连并刷新工具。认证信息始终脱敏。",
                #"{"type":"object","required":["action"],"properties":{"action":{"type":"string","enum":["list","get","add","update","delete","set_enabled","reconnect"]},"name":{"type":"string"},"url":{"type":"string"},"transport":{"type":"string","enum":["streamable_http","sse"]},"headers":{"type":"object","additionalProperties":{"type":"string"}},"enabled":{"type":"boolean"}},"additionalProperties":false}"#),
            declaration("app_config", "查看或修改 Amber 设置、权限、语音、SSH、云端、provider 和 API key。自动化模型用 models 域的 automation 槽和 reasoning.automation。快速判断模型的接口地址用 jev 域的 endpoint，空串恢复默认。先 list_domains 或 get 查询字段，values 只填变更项。凭据只返回配置状态。",
                #"{"type":"object","required":["action"],"properties":{"action":{"type":"string","enum":["list_domains","get","set","upsert","delete"]},"domain":{"type":"string"},"id":{"type":"string"},"values":{"type":"object"}},"additionalProperties":false}"#),
            declaration("data_manage", """
                按 domain/action 管理个人数据。id 指定目标，values 只放变更项。list 可用 state=active/archived/all。
                todo: list/update/reopen/pin/unpin/archive/unarchive/delete/clear_completed
                note: list/read/update/mark_read/pin/unpin/archive/unarchive/clear，云端动态用 source=cloud
                bot: list/update/rename/set_model/pin/unpin/archive/unarchive/delete，改名用 name，模型用 model_id
                device: list/rename/sync_status/sync_now。unpair 用 sync_status 返回的本机设备 id 和 values.role=cloud/mac。
                revoke 仅限 id=local，values.scope 取自 localConsent，撤销单项跨端授权。
                conversation: rename(title)/pin/unpin/export(format=markdown|pdf)/delete
                inbox: source=intent 当前会话意图候选 list/read/archive（忽略），不能批准或代发
                storyline: update(known_fact/mode/next_milestone_ms)/unmute(topic_key 作 id)/resume
                schedule: read/get(id,含 ui_template)/update(ui_template 或 reset_ui_template:true 或 ui_template_disabled 布尔值；title/prompt/fire_at/interval_minutes/watch_condition/stop_when_triggered/requires_foreground)/enable/disable/run_now/delete
                recipe: read/update/enable/disable/rollback，写入传 values.expected_hash，更新另传 workspace_path 和 candidate_hash，回滚另传 rollback_hash
                artifact: list/read/rename(name)/export/delete。miniapp: list/read/rename(name)/export/delete/update/data_write/bind/rollback，原 appId 作 id，回滚传 version 和 expectedBaseVersion。
                括号中的字段放在 values。unsupported 表示本机没有对应能力。
                """, #"{"type":"object","required":["domain","action"],"properties":{"domain":{"type":"string","enum":["todo","note","bot","device","conversation","inbox","storyline","schedule","recipe","artifact","miniapp"]},"action":{"type":"string"},"id":{"type":"string"},"values":{"type":"object"},"source":{"type":"string","enum":["local","cloud","intent"]},"state":{"type":"string","enum":["active","archived","all"]}},"additionalProperties":false}"#),
            declaration("composer_draft", "读取、填写、追加或清空当前输入框草稿。focus 控制键盘，submit 默认 false，代发将在当前任务成功结束后提交。",
                #"{"type":"object","required":["action"],"properties":{"action":{"type":"string","enum":["get","set","append","clear"]},"text":{"type":"string"},"focus":{"type":"boolean"},"submit":{"type":"boolean","default":false}},"additionalProperties":false}"#)
        ]
    }

    static func needsApproval(_ name: String, _ args: Object) -> Bool {
        if name == "composer_draft" { return args["submit"] as? Bool == true }
        if name == "data_manage", args["domain"] as? String == "artifact" { return true }
        return !["list_domains", "list", "get", "read", "sync_status"].contains(args["action"] as? String ?? "")
    }

    static func allowsStandardAutoApprove(_ name: String, _ args: Object) -> Bool {
        guard name == "data_manage", let action = args["action"] as? String else { return false }
        switch args["domain"] as? String {
        case "schedule": return ["update", "enable", "disable", "run_now", "delete"].contains(action)
        case "todo": return ["update", "reopen", "pin", "unpin", "archive", "unarchive"].contains(action)
        case "note": return ["update", "mark_read", "pin", "unpin", "archive", "unarchive"].contains(action)
        case "bot": return ["update", "rename", "set_model", "pin", "unpin", "archive", "unarchive"].contains(action)
        case "storyline": return ["update", "resume", "unmute"].contains(action)
        case "inbox": return action == "archive"
        case "device": return action == "rename" || action == "sync_now"
        case "conversation": return ["rename", "pin", "unpin"].contains(action)
        case "artifact": return action == "rename"
        case "miniapp": return action == "rename" || action == "data_write"
        default: return false
        }
    }

    // These operations require a fresh human decision even in fully managed mode.
    static func requiresConfirmation(_ name: String, _ args: Object, permissions: Object = [:]) -> Bool {
        guard needsApproval(name, args) else { return false }
        let action = args["action"] as? String
        let domain = args["domain"] as? String
        if name == "data_manage" {
            switch (domain, action) {
            case ("note", "clear"), ("todo", "clear_completed"), ("device", "unpair"), ("device", "revoke"),
                 ("conversation", "delete"), ("artifact", "delete"), ("miniapp", "delete"):
                return true
            default: return false
            }
        }
        if name == "mcp_manage" { return args["headers"] != nil || args["url"] != nil || action == "delete" }
        guard name == "app_config" else { return false }
        let values = args["values"] as? Object ?? [:]
        if action == "delete" || domain == "ssh_hosts" { return true }
        if values["execJavaScriptEnabled"] as? Bool == true { return true }
        if domain == "permissions", relaxesPermissions(values, current: permissions) { return true }
        let sensitive = ["api_key", "base_url", "credentials", "cloudAsrBaseUrl", "cloudAsrApiKey",
                         "cloudAsrLinkedProviderId", "authMode", "customHeaders", "customBodies"]
        if domain == "cloud", values["provider"] != nil { return true }
        let profile = values["profile"] as? Object ?? [:]
        return !Set(values.keys).isDisjoint(with: sensitive) ||
            !Set(profile.keys).isDisjoint(with: ["baseUrl", "provider", "linkedChatProviderId"])
    }

    private static func relaxesPermissions(_ values: Object, current: Object) -> Bool {
        // These enums are ordered from least to most permissive. Review modes run in reverse.
        func increases(_ next: Any?, _ previous: Any?, order: [String]) -> Bool {
            guard let value = next as? String, let target = order.firstIndex(of: value) else { return false }
            return target > (order.firstIndex(of: previous as? String ?? "") ?? 0)
        }
        if increases(values["mode"], current["mode"], order: IOSExecutionApprovalMode.allCases.map(\.rawValue)) ||
            increases(values["autoApprovalGate"], current["autoApprovalGate"], order: ["active", "shadow", "off"]) {
            return true
        }
        let policies = current["policies"] as? Object ?? [:]
        if let changes = values["policies"] as? Object, changes.contains(where: {
            increases($0.value, policies[$0.key], order: IOSAgentPermissionPolicy.allCases.map(\.rawValue))
        }) { return true }
        return values.contains { key, value in
            guard let enabled = value as? Bool else { return false }
            return key == "smartRiskReview" ? !enabled : enabled
        }
    }

    static func address(_ endpoint: String) -> String {
        var url = URLComponents(string: endpoint)
        url?.user = nil
        url?.password = nil
        url?.query = nil
        url?.fragment = nil
        return url?.string ?? ""
    }

    static func jevEndpoints(_ jev: IOSJevSettings) -> Object {
        ["endpoint": address(jev.resolvedEndpoint?.absoluteString ?? ""),
         "defaultEndpoint": address(jev.defaultEndpoint?.absoluteString ?? ""),
         "customEndpoint": address(jev.customEndpoint ?? "")]
    }

    static func preview(_ name: String, _ args: Object) -> String {
        if name == "composer_draft" { return args["text"] as? String ?? "当前输入框草稿" }
        let values = args["values"] as? Object
        var keys = values?.keys.sorted() ?? args.keys.sorted()
        if name == "app_config" {
            let jev = args["domain"] as? String == "jev" ? values : values?["jev"] as? Object
            if let raw = jev?["endpoint"] as? String {
                let value = raw.trimmingCharacters(in: .whitespaces)
                keys.append(value.isEmpty ? "恢复默认地址" : address(value.contains("://") ? value : "https://" + value))
            }
        }
        if name == "data_manage", args["domain"] as? String == "device" {
            keys = keys.map { key in
                guard ["scope", "role"].contains(key), let value = values?[key] as? String else { return key }
                return key + "=" + value
            }
        }
        return ["action", "name", "domain", "id", "url"].compactMap { key in (args[key] as? String).map { key == "url" ? address($0) : $0 } }
            .joined(separator: " · ") + "\n" + keys.joined(separator: "、")
    }

    static func reason(_ name: String, _ args: Object) -> String {
        if name == "composer_draft" { return "任务结束后会以你的身份发送草稿。" }
        if name == "data_manage" {
            switch args["action"] as? String {
            case "clear": return "将清空本机全部便签，包括已归档的便签。此操作无法撤销。"
            case "clear_completed": return "将删除未归档的已完成待办，并隐藏已完成的外部任务。删除会随待办同步。"
            case "unpair": return "将断开这台 iPhone 的指定配对，移除本机保存的连接和对应缓存。"
            case "revoke": return "将撤销这台 iPhone 的指定跨端工具授权。"
            case "delete": return "将删除指定记录，请确认目标。"
            case "run_now": return "将立即运行指定计划，可能触发通知或实际操作。"
            case "update" where args["domain"] as? String == "schedule":
                if let values = args["values"] as? Object, !values.isEmpty,
                   Set(values.keys).isSubset(of: ScheduledCardEdit.keys) {
                    return "将修改定时任务的卡片样式，保留原有执行计划。"
                }
                return "将修改定时任务，请核对变更。"
            case "rollback" where args["domain"] as? String == "recipe":
                return (args["values"] as? Object)?["rollback_hash"] as? String == "remove"
                    ? "将撤销首次安装并移除这份工作流。" : "将恢复该工作流的上一版本。"
            default: return "将修改指定数据，请核对操作和范围。"
            }
        }
        if args["domain"] as? String == "permissions" { return "将修改工具审批或风控策略，请核对变更。" }
        if args["domain"] as? String == "sync" { return "将修改跨端同步范围，开启后会上传相应数据。" }
        return name == "mcp_manage" ? "将更新 MCP 连接。更换地址时，原认证头会随请求发往新地址。" : "将修改 Amber 设置。"
    }
}

extension ChatViewModel {
    func editAgentDraft(_ args: IOSEditableTool.Object, runID: String) throws -> IOSEditableTool.Object {
        let state = currentRun.state
        let text = args["text"] as? String
        let draft: String
        switch args["action"] as? String {
        case "get": draft = inputText
        case "clear": draft = ""
        case "set", "append":
            guard let text else { throw IOSEditableTool.Invalid("缺少 text") }
            draft = args["action"] as? String == "append" ? inputText + text : text
        default: throw IOSEditableTool.Invalid("未知草稿操作")
        }
        let submit = args["submit"] as? Bool == true
        if submit && (!pendingImages.isEmpty || !pendingMedia.isEmpty || pendingSelectedFilePreview != nil) {
            throw IOSEditableTool.Invalid("输入框有待发送的附件，请先处理附件")
        }
        if submit && draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw IOSEditableTool.Invalid("草稿为空")
        }
        if args["action"] as? String != "get" {
            inputText = draft
            state.queuedDraft = nil
        }
        if let focus = args["focus"] as? Bool { state.agentFocusRequest = focus }
        if submit { state.queuedDraft = (runID, draft) }
        return ["ok": true, "text": draft, "queued": state.queuedDraft != nil]
    }

    func settleAgentDraft(_ state: ChatConversationRunState, runID: String, completed: Bool) {
        guard let pending = state.queuedDraft, pending.runID == runID else { return }
        state.queuedDraft = nil
        guard completed, currentRun.state === state else { return }
        // Leave the host's terminal callback before entering the normal send pipeline.
        Task { @MainActor [weak self] in
            guard let self, currentRun.state === state, !isGenerationActive,
                  inputText == pending.text, pendingImages.isEmpty, pendingMedia.isEmpty,
                  pendingSelectedFilePreview == nil else { return }
            _ = sendMessage()
        }
    }
}

extension ChatToolRuntime {
    typealias Fields = IOSEditableTool.Object
    typealias InvalidEdit = IOSEditableTool.Invalid

    private func requiresEditableConfirmation(_ name: String, _ args: Fields) -> Bool {
        let permissions = name == "app_config" && args["domain"] as? String == "permissions" ? permissionConfig() : [:]
        return IOSEditableTool.requiresConfirmation(name, args, permissions: permissions)
    }

    func needsEditableApproval(_ name: String, _ args: Fields) -> Bool {
        if requiresEditableConfirmation(name, args) { return true }
        if effectiveHighRiskAutoApproveEnabled || !IOSEditableTool.needsApproval(name, args) { return false }
        return !effectiveGlobalAutoApproveEnabled || !IOSEditableTool.allowsStandardAutoApprove(name, args)
    }

    func executeEditable(_ pending: ChatPendingToolApproval, input: String, confirmed: Bool = false,
                         reviewedCloud: IOSCloudConfigSnapshot? = nil) async -> String {
        do {
            guard let args = ChatToolCallParsing.jsonObject(input), let action = args["action"] as? String else {
                throw InvalidEdit("缺少 action")
            }
            if !confirmed && requiresEditableConfirmation(pending.toolCall.toolName, args) {
                return IOSWorkspaceStore.json(["ok": false, "status": "requires_user_action", "error": "需要前台确认"])
            }
            let result: Fields
            switch pending.toolCall.toolName {
            case "composer_draft":
                guard let editComposer else { throw InvalidEdit("当前没有可编辑的输入框") }
                result = try editComposer(args, pending.runId)
            case "mcp_manage": result = try await manageMcp(action, args)
            case "data_manage": result = try await manageData(action, args, pending)
            case "app_config":
                if confirmed, args["domain"] as? String == "cloud", reviewedCloud == nil {
                    throw InvalidEdit("云端配置审批已过期，请重新确认")
                }
                result = try await appConfig(action, args, pending, reviewedCloud: reviewedCloud)
            default: throw InvalidEdit("未知操作")
            }
            return IOSWorkspaceStore.json(result)
        } catch {
            return IOSWorkspaceStore.json(["ok": false, "error": IOSCredentialRedactor.redactCredentials(error.localizedDescription)])
        }
    }

    func refreshEditableMcpCatalog(_ bridge: IosToolExposureBridge, recipes: IOSDynamicToolCatalogSnapshot?) {
        let names = mcpManager.tools.filter { changedMcpServers.contains($0.serverName) && $0.tool.enabled }
            .map { ToolKt.expandedMcpToolName(server: $0.serverName, tool: $0.tool.name) }
        changedMcpServers.removeAll()
        let base = bridge.fullToolDeclarations().filter { !ToolKt.isExpandedMcpToolName(name: $0.name) }
        let expanded = expandedMcpToolDeclarations(mcpManager: mcpManager)
        bridge.replaceFullCatalog(tools: base + expanded, recipeSearchInfo: recipes?.searchInfoByName ?? [:])
        bridge.exposeToolNames(names: names)
    }

    private func manageMcp(_ action: String, _ args: Fields) async throws -> Fields {
        let name = (args["name"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        func summary(_ server: IOSMcpServerConfig) -> Fields {
            return ["name": server.name, "transport": server.transportKey, "enabled": server.enabled,
                    "url": IOSEditableTool.address(server.url), "tools": server.tools.filter(\.enabled).map(\.name),
                    "headers": server.headers.mapValues { _ in "[redacted]" }]
        }
        if action == "list" { return ["ok": true, "servers": mcpConfigStore.servers.map { summary($0) }] }
        guard !name.isEmpty else { throw InvalidEdit("需要服务名称 name") }
        let old = mcpConfigStore.servers.first { $0.name == name }
        guard action == "add" ? old == nil : old != nil else { throw InvalidEdit("服务名称重复或不存在") }
        switch action {
        case "get":
            guard let old else { throw InvalidEdit("服务不存在") }
            return ["ok": true, "server": summary(old)]
        case "add", "update":
            guard let url = (args["url"] as? String) ?? old?.url, let endpoint = URL(string: url),
                  ["https", "http"].contains(endpoint.scheme?.lowercased()), endpoint.host != nil,
                  let headers = (args["headers"] ?? old?.headers ?? [:]) as? [String: String] else {
                throw InvalidEdit("请检查 MCP 地址和认证头")
            }
            let enabled = args["enabled"] as? Bool ?? old?.enabled ?? true
            let tools = old?.tools ?? []
            let server: IOSMcpServerConfig
            switch args["transport"] as? String ?? old?.transportKey ?? "streamable_http" {
            case "sse": server = .sse(name: name, url: url, headers: headers, enabled: enabled, tools: tools)
            case "streamable_http": server = .streamableHTTP(name: name, url: url, headers: headers, enabled: enabled, tools: tools)
            default: throw InvalidEdit("未知 MCP 传输方式")
            }
            try mcpConfigStore.upsert(server)
        case "set_enabled":
            guard let enabled = args["enabled"] as? Bool else { throw InvalidEdit("缺少 enabled") }
            _ = mcpConfigStore.setEnabled(named: name, enabled: enabled)
        case "delete": mcpConfigStore.remove(named: name)
        case "reconnect": break
        default: throw InvalidEdit("未知 MCP 操作")
        }
        await mcpManager.reconnectConfiguredServer(name)
        changedMcpServers.insert(name)
        let current = mcpConfigStore.servers.first { $0.name == name }
        let connected = mcpManager.statusByServer[name] == .connected
        return ["ok": connected || current?.enabled != true, "saved": action != "reconnect",
                "connected": connected, "before": old.map { summary($0) } ?? [:],
                "after": current.map { summary($0) } ?? [:],
                "tools": mcpManager.tools.filter { $0.serverName == name && $0.tool.enabled }.map {
                    ToolKt.expandedMcpToolName(server: name, tool: $0.tool.name)
                }]
    }
}

extension IOSEditableTool {
    static let extensionFields = ["dynamicSubAgents", "subAgentMaxConcurrentRuns", "subAgentTimeoutMinutes",
                                  "subAgentModelPool", "dynamicSeatGeneration", "seatWebSearch", "councilLimits",
                                  "councilSeats", "jev", "pluginEnabled", "pluginEvent"]
}

extension ChatToolRuntime {
    func extensionConfig(_ action: String, _ args: Fields, _ pending: ChatPendingToolApproval,
                         council: IOSCouncilRoomSettingsStore = .shared) async throws -> Fields {
        let unsupported: Fields = ["ok": false, "status": "unsupported"]
        let values = args["values"] as? Fields ?? [:]
        let id = args["id"] as? String
        let fields = IOSEditableTool.extensionFields
        guard ["get", "set", "upsert"].contains(action), Set(values.keys).isSubset(of: fields) else { return unsupported }
        let store = pluginToolService.pluginStore
        @MainActor func pluginRows() throws -> [Fields] {
            let events = try store.eventStates(includeDisabled: true)
            let plugins = store.listInstalledPlugins().filter { id == nil || id == $0.package.manifest.id }
            return try plugins.map { installed in
                let manifest = installed.package.manifest
                let schedule = try events.filter { $0.pluginId == manifest.id }.map { event in
                    try event.statusJSON().filter {
                        ["trigger_id","hook_id","enabled","intervalMinutes","cron","cooldownMinutes","quietHours","missedPolicy"].contains($0.key)
                    }
                }
                // MCP-backed handlers refer to the configured server. Never read plugin KV or return headers.
                let servers = Set(manifest.tools.compactMap { $0.remote?.server })
                let refs: [Fields] = servers.sorted().map { name in
                    let server = mcpConfigStore.servers.first { $0.name == name }
                    return ["credentialRef": "mcp:" + name, "configured": server?.headers.isEmpty == false,
                            "writable": false, "lastUpdatedAt": NSNull()]
                }
                return ["id": manifest.id, "version": manifest.version, "hash": installed.package.hash,
                        "pluginEnabled": installed.isEnabled, "events": schedule, "credentials": refs]
            }
        }
        @MainActor func snapshot() throws -> Fields {
            let limits = council.settings.limits
            let jev = sharedSettings.jevSettings
            var quick: Fields = ["apiStyle": jev.apiStyle.rawValue, "providerModel": jev.providerModel,
                                 "pinnedModelVersion": jev.pinnedModelVersion ?? "",
                                 "credential": ["credentialRef": "jev", "configured": sharedSettings.hasJevApiKey(),
                                                "writable": true, "lastUpdatedAt": NSNull()] as Fields]
            quick.merge(IOSEditableTool.jevEndpoints(jev)) { _, endpoint in endpoint }
            var result: Fields = [
                "dynamicSubAgents": sharedSettings.allowsDynamicSubAgents,
                "subAgentMaxConcurrentRuns": sharedSettings.subAgentMaxConcurrentRuns,
                "subAgentTimeoutMinutes": sharedSettings.subAgentTimeoutMinutes,
                "subAgentModelPool": sharedSettings.subAgentModelPool.map { $0.modelId.toHexDashString() },
                "dynamicSeatGeneration": council.dynamicSeatGeneration, "seatWebSearch": council.seatWebSearch,
                "councilLimits": ["maxSeats": limits.maxSeats, "defaultRounds": limits.defaultRounds,
                                  "seatTimeoutSeconds": limits.seatTimeoutSeconds, "outputBudgetCharacters": limits.outputBudgetCharacters],
                "councilSeats": sharedSettings.savedCouncilSeats, "jev": quick
            ]
            if action == "get" || id != nil { result["plugins"] = try pluginRows() }
            return action == "get" ? result : result.filter { values[$0.key] != nil || $0.key == "plugins" }
        }
        let before = try snapshot()
        if action == "get" {
            return ["ok": true, "fields": fields, "values": before,
                    "hint": "用 id 指定插件，pluginEvent 传 trigger_id 或 hook_id 及 enabled 或调度参数。MCP 认证由 mcp_manage 维护。jev 可设置 apiStyle、endpoint、providerModel 和 pinnedModelVersion。endpoint 传空串恢复默认。"]
        }
        guard !values.isEmpty else { throw InvalidEdit("请提供扩展设置") }
        if let id {
            guard values.count == 1, let installed = (before["plugins"] as? [Fields])?.first,
                  let hash = installed["hash"] as? String else { return ["ok": false, "status": "not_found"] }
            if let enabled = values["pluginEnabled"] as? Bool {
                let output = await pluginToolService.execute(toolName: enabled ? "plugin_enable" : "plugin_disable",
                    arguments: IOSWorkspaceStore.json(["id": id, "expected_hash": hash]))
                guard ChatToolCallParsing.jsonObject(output)?["ok"] as? Bool == true else { throw InvalidEdit("插件状态保存失败") }
            } else if let changes = values["pluginEvent"] as? Fields {
                let allowed = ["trigger_id","hook_id","enabled","missed_policy","interval_minutes","cron","cooldown_minutes","quiet_hours"]
                guard Set(changes.keys).isSubset(of: allowed),
                      (changes["trigger_id"] == nil) != (changes["hook_id"] == nil) else { return unsupported }
                var event = changes
                event["plugin_id"] = id
                if let enabled = changes["enabled"] as? Bool {
                    guard changes.count == 2 else { return unsupported }
                    event["action"] = enabled ? "enable" : "disable"
                } else {
                    guard changes["enabled"] == nil else { return unsupported }
                    event["action"] = "update"
                }
                let output = try await pluginToolService.control(event)
                guard ChatToolCallParsing.jsonObject(output)?["ok"] as? Bool == true else { throw InvalidEdit("触发器保存失败") }
            } else { return unsupported }
        } else if let jev = values["jev"] as? Fields {
            guard values.count == 1, !jev.isEmpty, Set(jev.keys).isSubset(of: ["apiStyle","endpoint","providerModel","pinnedModelVersion"]),
                  jev.values.allSatisfy({ $0 is String }) else { return unsupported }
            let result = try await appConfig("set", ["domain": "jev", "values": jev], pending)
            guard result["ok"] as? Bool == true else { return result }
        } else if let seats = values["councilSeats"] {
            guard values.count == 1 else { return unsupported }
            let result = try await appConfig("set", ["domain": "settings", "values": ["councilSeats": seats]], pending)
            guard result["ok"] as? Bool == true else { return result }
        } else {
            guard Set(values.keys).isSubset(of: ["dynamicSubAgents","subAgentMaxConcurrentRuns","subAgentTimeoutMinutes",
                                                 "subAgentModelPool","dynamicSeatGeneration","seatWebSearch","councilLimits"]) else { return unsupported }
            for key in ["dynamicSubAgents", "dynamicSeatGeneration", "seatWebSearch"] where values[key] != nil {
                guard let flag = values[key] as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID() else { return unsupported }
            }
            func integer(_ key: String, _ old: Int, _ range: ClosedRange<Int>) throws -> Int {
                guard let value = values[key] else { return old }
                guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
                      let number = Int(n.stringValue), range.contains(number) else { throw InvalidEdit("设置值无效 \(key)") }
                return number
            }
            let count = try integer("subAgentMaxConcurrentRuns", sharedSettings.subAgentMaxConcurrentRuns, 1...10)
            let minutes = try integer("subAgentTimeoutMinutes", sharedSettings.subAgentTimeoutMinutes, 1...60)
            var limits = council.settings.limits
            if let raw = values["councilLimits"] {
                guard let patch = raw as? [String: Int], !patch.isEmpty,
                      Set(patch.keys).isSubset(of: ["maxSeats","defaultRounds","seatTimeoutSeconds","outputBudgetCharacters"]) else { return unsupported }
                limits.maxSeats = patch["maxSeats"] ?? limits.maxSeats
                limits.defaultRounds = patch["defaultRounds"] ?? limits.defaultRounds
                limits.seatTimeoutSeconds = patch["seatTimeoutSeconds"] ?? limits.seatTimeoutSeconds
                limits.outputBudgetCharacters = patch["outputBudgetCharacters"] ?? limits.outputBudgetCharacters
                guard limits == limits.normalized() else { throw InvalidEdit("议会限制超出可用范围") }
            }
            if let raw = values["subAgentModelPool"] {
                guard let ids = raw as? [String], Set(ids).count == ids.count,
                      ids.allSatisfy({ id in
                          VoiceChatTarget.resolve(in: sharedSettings.snapshot, selectedID: id)?.model.id.toHexDashString() == id
                      }) else { throw InvalidEdit("子代理模型不可用或重复") }
                sharedSettings.setSubAgentModelPool(modelIds: ids)
            }
            if values["subAgentMaxConcurrentRuns"] != nil || minutes != sharedSettings.subAgentTimeoutMinutes {
                guard sharedSettings.setSubAgentExecutionLimits(
                    maxConcurrentRuns: values["subAgentMaxConcurrentRuns"] == nil ? nil : count, timeoutMinutes: minutes
                ) else { throw InvalidEdit("子代理执行设置未保存") }
            }
            if let enabled = values["dynamicSubAgents"] as? Bool { sharedSettings.setDynamicSubAgentsAllowed(enabled) }
            if let dynamic = values["dynamicSeatGeneration"] as? Bool { council.dynamicSeatGeneration = dynamic }
            if let search = values["seatWebSearch"] as? Bool { council.seatWebSearch = search }
            if limits != council.settings.limits { council.settings.limits = limits }
        }
        let after = try snapshot()
        return ["ok": true, "domain": "extensions", "before": before, "after": after,
                "effective": id == nil ? "next_turn" : "immediate"]
    }
}
