import Foundation
@preconcurrency import Shared

enum IOSMiniAppTools {
    static let reads: Set<String> = ["miniapp_list", "miniapp_read"]
    static let writes: Set<String> = ["miniapp_data_write", "miniapp_update", "miniapp_bind"]
    static let names = reads.union(writes)
    static let guidance = """
    先用 miniapp_list 找原应用，按 appId 用 miniapp_read 查清原键。记账、改账用 miniapp_data_write，改界面才用 miniapp_update。只有用户明确要新应用且没有对应目标时才创建。测试、核算和回执用文字，未在原应用确认写入就说未入账。目标不清或冲突先查清，禁止另建副本。旧应用未授权请主会话按用户指定 miniapp_bind。其余工具用 tool_search 精确查名。
    """

    static var declarations: [Tool] {
        let tools = [
            ("miniapp_list", guidance,
             #"{"query":{"type":"string"},"appId":{"type":"string"}}"#, []),
            ("miniapp_read", "keys 列原键；data 指定 store 和 key 或非空 prefix。按 nextCursor 读完，segmented 按 key 和 offset 拼接同 etag 的 JSON。source 按 nextOffset 读取同版本完整 HTML。",
             #"{"appId":{"type":"string"},"view":{"type":"string","enum":["keys","data","source"]},"store":{"type":"string","enum":["storage","sharedStore"]},"key":{"type":"string"},"prefix":{"type":"string"},"cursor":{"type":"string"},"offset":{"type":"integer"}}"#, ["appId","view"]),
            ("miniapp_data_write", "只写原键。append 用稳定记录 ID 重试；patch 浅合并对象；upsert 整值替换；delete 删键。后三者须 ifMatch=原 etag，首次 upsert 传 absent。失败先回读，禁止重记。",
             #"{"appId":{"type":"string"},"store":{"type":"string","enum":["storage","sharedStore"]},"op":{"type":"string","enum":["append","patch","upsert","delete"]},"key":{"type":"string"},"value":{},"ifMatch":{"type":"string"}}"#, ["appId","store","op","key"]),
            ("miniapp_update", "只在获准改界面或逻辑时提交完整原应用，保留原存储键和已有数据。先读取完整源码，禁止用截断片段覆盖。",
             #"{"appId":{"type":"string"},"expectedBaseVersion":{"type":"integer"},"output":{"type":"object","properties":{"title":{"type":"string"},"description":{"type":"string"},"html":{"type":"string"},"icon":{"type":"string"},"category":{"type":"string"},"permissions":{"type":"array","items":{"type":"string"}}},"required":["title","description","html"]}}"#, ["appId","expectedBaseVersion","output"]),
            ("miniapp_bind", "仅主会话按用户指定授权已有 Bot 操作原应用。data 数据读写，edit 另含源码读写，none 撤销。",
             #"{"appId":{"type":"string"},"botId":{"type":"string"},"access":{"type":"string","enum":["data","edit","none"]}}"#, ["appId","botId","access"])
        ]
        return tools.map { name, description, properties, required in
            let fields = required.map { "\"\($0)\"" }.joined(separator: ",")
            return IosToolExposureBridgeKt.createDynamicWorkflowToolDeclaration(
                toolId: name, version: "1", description: description,
                inputsJson: #"{"type":"object","properties":\#(properties),"required":[\#(fields)],"additionalProperties":false}"#,
                effectClass: reads.contains(name) ? "pure" : "sideEffect")
        }
    }

    @MainActor
    static func addTargetParameter(_ tool: Tool) -> Tool {
        guard ["spawn_agent", "subagent_dispatch"].contains(tool.name),
              let schema = tool.parametersJsonSchema(), var object = ChatToolCallParsing.jsonObject(schema),
              var properties = object["properties"] as? [String: Any] else { return tool }
        properties["miniapp_id"] = ["type": "string", "description": "仅委派指定小应用。tool_scope 显式列出需要的 miniapp_* 工具，不能授权绑定。"]
        object["properties"] = properties
        let extended = IosToolExposureBridgeKt.createDynamicWorkflowToolDeclaration(
            toolId: tool.name, version: "1", description: tool.description_,
            inputsJson: IOSWorkspaceStore.json(object), effectClass: "pure")
        return Tool(name: tool.name, description: tool.description_, parameters: extended.parameters,
                    systemPrompt: tool.systemPrompt, needsApproval: tool.needsApproval,
                    allowsAutoApproval: tool.allowsAutoApproval, mandatoryApproval: tool.mandatoryApproval,
                    execute: tool.execute)
    }

    @MainActor
    static func approval(_ call: UIMessagePart.Tool) -> McpToolApprovalRequest {
        let args = ChatToolCallParsing.jsonObject(call.input) ?? [:]
        let preview = ["appId", "botId", "access", "store", "op", "key", "expectedBaseVersion"].compactMap {
            args[$0].map { String(describing: $0) }
        }.joined(separator: " · ")
        let reason = switch call.toolName {
        case "miniapp_bind": "允许修改这位专职 Bot 对小应用的权限？"
        case "miniapp_update": "允许更新小应用的代码和权限声明？"
        default: "允许修改小应用中的这条数据？"
        }
        return McpToolApprovalRequest(id: ChatToolCallParsing.requestId(for: call), serverName: "小应用",
                                      toolName: call.toolName, argumentsPreview: preview, reason: reason)
    }
}

@MainActor
extension IOSMiniAppRepository {
    func performTool(_ name: String, input: String, owner: String, policy: IOSMiniAppBridgePolicy,
                     bots: SpecialistBotStore = .shared, delegatedId: String? = nil,
                     allowBinding: Bool = true) -> String {
        do {
            guard !Task.isCancelled, policy.miniAppEnabled, !owner.isEmpty else { throw MiniAppFailure.denied }
            try checkReady()
            let botId = try bots.miniAppBotId(owner)
            let args = try JSONDecoder().decode(MiniAppFields.self, from: Data(input.utf8))
            guard args["namespace"] == nil else { throw MiniAppFailure.denied }
            let id = args["appId"]?.stringValue
            if let delegatedId, let id, id != delegatedId { throw MiniAppFailure.denied }
            var result: MiniAppFields
            if name == "miniapp_list" {
                let query = Self.canonicalTitle(args["query"]?.stringValue ?? "")
                let matches: [IOSMiniAppJSONValue] = try list().compactMap { app in
                    guard (delegatedId == nil || app.id == delegatedId), (id == nil || app.id == id),
                          query.isEmpty || Self.canonicalTitle(app.title).contains(query),
                          let level = access(app.id, botId: botId) else { return nil }
                    try checkReady(app.id)
                    var fields = app.miniAppMetadata
                    fields["access"] = .string(level)
                    return .object(fields)
                }
                result = ["items": .array(matches)]
            } else {
                guard let id, !id.isEmpty else { throw MiniAppFailure.invalid }
                guard let level = access(id, botId: botId) else { throw MiniAppFailure.denied }
                try checkReady(id)
                guard let app = get(id) else { throw MiniAppFailure.notFound }
                let stores = allowedStores(app, policy: policy)
                switch name {
                case "miniapp_bind":
                    guard allowBinding, delegatedId == nil, botId == nil else { throw MiniAppFailure.denied }
                    guard let bot = bots.findById(args["botId"]?.stringValue),
                          let access = args["access"]?.stringValue else { throw MiniAppFailure.notFound }
                    try bind(id, botId: bot.id, access: access)
                    result = ["appId": .string(id), "botId": .string(bot.id), "access": .string(access)]
                case "miniapp_read" where args["view"] == .string("source"):
                    guard level == "edit" else { throw MiniAppFailure.denied }
                    result = app.miniAppMetadata
                    result["icon"] = app.iconEmoji.map(IOSMiniAppJSONValue.string) ?? .null
                    result["category"] = .string(app.category)
                    result["versions"] = .array(versions(appId: id).map { .number(Double($0.versionNumber)) })
                    let source = IOSCredentialRedactor.redactCredentials(app.htmlContent)
                    result.merge(try chunk(source, offset: args["offset"])) { _, new in new }
                case "miniapp_rename", "miniapp_delete", "miniapp_export":
                    guard level == "edit", delegatedId == nil else { throw MiniAppFailure.denied }
                    if name == "miniapp_rename" {
                        let title = ((args["name"] ?? args["title"])?.stringValue ?? "")
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !title.isEmpty, title.count <= 40 else { throw MiniAppFailure.invalid }
                        try rename(id: id, title: title, description: app.description)
                        guard let saved = get(id), saved.title == title else { throw MiniAppFailure.storage }
                        result = saved.miniAppMetadata
                    } else if name == "miniapp_delete" {
                        try delete(id: id)
                        result = ["appId": .string(id), "deleted": .bool(true)]
                    } else {
                        result = ["source": .string(IOSCredentialRedactor.redactCredentials(app.htmlContent))]
                    }
                case "miniapp_rollback":
                    guard level == "edit", delegatedId == nil else { throw MiniAppFailure.denied }
                    guard case .number(let version) = args["version"], let number = Int(exactly: version),
                          case .number(let expected) = args["expectedBaseVersion"], let base = Int(exactly: expected)
                    else { throw MiniAppFailure.invalid }
                    guard app.version == base else { throw MiniAppFailure.conflict }
                    let restored = number == base ? app : try restoreVersion(appId: id, versionNumber: number)
                    guard let restored else { throw MiniAppFailure.notFound }
                    result = restored.miniAppMetadata
                    result["changed"] = .bool(restored.version != base)
                case "miniapp_update":
                    guard level == "edit" else { throw MiniAppFailure.denied }
                    result = try updateCode(app, args)
                case "miniapp_read" where args["view"] == .string("keys"):
                    result = try queryData(id: id, stores: stores, keysOnly: true, args: args)
                case "miniapp_read", "miniapp_data_write":
                    guard let store = args["store"]?.stringValue, stores.contains(store) else { throw MiniAppFailure.denied }
                    if name == "miniapp_read" {
                        guard args["view"] == .string("data") else { throw MiniAppFailure.invalid }
                        result = try queryData(id: id, stores: [store], keysOnly: false, args: args)
                    } else {
                        result = try mutateData(id: id, store: store, args: args)
                    }
                default: throw MiniAppFailure.invalid
                }
            }
            result["ok"] = .bool(true)
            return try IOSMiniAppJSONValue.object(result).jsonText()
        } catch {
            return IOSWorkspaceStore.json(["ok": false, "error": MiniAppFailure.code(error)])
        }
    }

    private func updateCode(_ app: IOSMiniAppRecord, _ args: MiniAppFields) throws -> MiniAppFields {
        guard case .number(let version) = args["expectedBaseVersion"], let base = Int(exactly: version),
              case .object(let fields) = args["output"], fields["appId"] == nil, fields["id"] == nil else {
            throw MiniAppFailure.invalid
        }
        guard base == app.version else { throw MiniAppFailure.conflict }
        let output = try IOSMiniAppOutputParser().parse(IOSMiniAppJSONValue.object(fields).jsonText())
        let current = IOSMiniAppGeneratedOutput(title: app.title, description: app.description,
            icon: app.iconEmoji, category: app.category, permissions: app.permissions, html: app.htmlContent)
        var record = app
        if current != output {
            guard let updated = try saveRevision(appId: app.id, output: output, expectedBaseVersion: base) else {
                throw MiniAppFailure.notFound
            }
            record = updated
        }
        return ["appId": .string(record.id), "version": .number(Double(record.version)),
                "htmlHash": .string(record.htmlHash), "changed": .bool(record.version != app.version)]
    }
}

private extension IOSMiniAppRecord {
    var miniAppMetadata: MiniAppFields {
        ["appId": .string(id), "title": .string(IOSCredentialRedactor.redactCredentials(title)),
         "description": .string(IOSCredentialRedactor.redactCredentials(description)),
         "version": .number(Double(version)), "htmlHash": .string(htmlHash),
         "permissions": .array(permissions.map { .string($0) })]
    }
}

@MainActor
extension ChatToolRuntime {
    func manageMiniApp(_ action: String, _ args: Fields, _ pending: ChatPendingToolApproval) async throws -> Fields {
        let allowed: Set<String>
        switch action {
        case "list": allowed = ["query"]
        case "read": allowed = ["view", "store", "key", "prefix", "cursor", "offset"]
        case "update": allowed = ["expectedBaseVersion", "output"]
        case "data_write": allowed = ["store", "key", "op", "value", "ifMatch"]
        case "bind": allowed = ["botId", "access"]
        case "rollback": allowed = ["version", "expectedBaseVersion"]
        case "rename": allowed = ["name", "title"]
        case "export", "delete": allowed = []
        default: return ["ok": false, "status": "unsupported"]
        }
        var values = args["values"] as? Fields ?? [:]
        guard Set(values.keys).isSubset(of: allowed), action != "rename" || values.count == 1
        else { return ["ok": false, "status": "unsupported"] }
        let id = (args["id"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard action == "list" || !id.isEmpty else { throw InvalidEdit("缺少原小应用 id") }
        if !id.isEmpty { values["appId"] = id }
        if action == "read", values["view"] == nil { values["view"] = "keys" }
        // data_manage has already applied its approval gate. Reuse the native execution path for
        // ownership, delegation scope, relay checks, data grants and optimistic writes.
        let call = toolCall(name: "miniapp_" + action, input: IOSWorkspaceStore.json(values))
        let response = await performMiniAppAfterApproval(call, conversationId: pending.conversationId,
                                                         messages: pending.baseMessages)
        guard let result = ChatToolCallParsing.jsonObject(response) else { throw InvalidEdit("小应用回执无效") }
        if action == "export", result["ok"] as? Bool == true {
            guard let source = result["source"] as? String else { throw InvalidEdit("小应用导出内容缺失") }
            return try await exportMiniApp(source, pending)
        }
        return result
    }

    func exportMiniApp(_ redactedSource: String, _ pending: ChatPendingToolApproval) async throws -> Fields {
        await workspaceStore.hydrateAsyncIfNeeded()
        try Task.checkCancellation()
        guard isToolCapabilityEnabledNow("workspace_file_write", policy: pending.executionPolicy)
        else { return ["ok": false, "status": "denied"] }
        let output = await workspaceStore.executeTool(toolName: "workspace_file_write", input: IOSWorkspaceStore.json([
            "content": redactedSource, "path": "miniapp-\(UUID().uuidString).html", "overwrite": false
        ]))
        guard let result = ChatToolCallParsing.jsonObject(output) else { throw InvalidEdit("工作区回执无效") }
        return result
    }

    var miniAppPolicy: IOSMiniAppBridgePolicy {
        let settings = sharedSettings.agentRuntime.miniApp
        return IOSMiniAppBridgePolicy(miniAppEnabled: settings.enabled, sharedStoreEnabled: settings.sharedStoreEnabled)
    }

    func needsMiniAppApproval(_ name: String) -> Bool {
        IOSMiniAppTools.writes.contains(name) && !IOSToolApprovalPolicyResolver.shouldAutoApprove(
            tier: IOSToolApprovalPolicyResolver.tier(forToolName: name), capabilityPolicy: nil,
            globalAutoApprove: effectiveGlobalAutoApproveEnabled, highRiskAutoApprove: effectiveHighRiskAutoApproveEnabled)
    }

    func executeMiniApp(_ call: UIMessagePart.Tool, conversationId: KotlinUuid?, messages: [UIMessage],
                        approved: Bool) async -> String {
        guard approved || !needsMiniAppApproval(call.toolName) else { return #"{"ok":false,"error":"denied"}"# }
        return await performMiniAppAfterApproval(call, conversationId: conversationId, messages: messages)
    }

    private func performMiniAppAfterApproval(_ call: UIMessagePart.Tool, conversationId: KotlinUuid?,
                                             messages: [UIMessage]) async -> String {
        let denied = #"{"ok":false,"error":"denied"}"#
        guard let conversationId, let service = orchestrationToolService else { return denied }
        let owner = conversationId.toHexDashString()
        let config = IOSOrchestrationConfigurationCodec.orchestrationConfiguration(from: messages)
        let parent: String?
        do { parent = try await service.miniAppParent(owner) } catch { return denied }
        if parent != nil || config != nil {
            guard parent != nil, config?.miniAppId != nil, config?.toolScope?.contains(call.toolName) == true,
                  call.toolName != "miniapp_bind" else { return denied }
        }
        let user = messages.last { $0.role == .user }
        if let user, let target = ChatRuntimeContextBuilder.relayField(user, BotCollaborationToolCatalog.relayTargetBotIdMetadataKey),
           SpecialistBotStore.shared.findByConversationId(parent ?? owner)?.id != target { return denied }
        if call.toolName == "miniapp_bind", ChatRuntimeContextBuilder.isScheduledWakeConversation(messages) {
            return denied
        }
        if call.toolName == "miniapp_data_write", let user {
            let text = ChatRuntimeContextBuilder.realUserText(of: user)
            if ["别入账", "不要入账", "不要记账", "只试算", "仅试算"].contains(where: text.contains) { return denied }
        }
        let repository = IOSMiniAppRepository.shared
        await repository.hydrateAsyncIfNeeded()
        return repository.performTool(call.toolName, input: call.input, owner: parent ?? owner, policy: miniAppPolicy,
                                      delegatedId: config?.miniAppId,
                                      allowBinding: user.map { !BotCollaborationCoordinator.isRelayMessage($0) } == true)
    }
}
