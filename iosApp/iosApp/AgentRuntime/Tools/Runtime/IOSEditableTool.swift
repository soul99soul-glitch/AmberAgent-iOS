import Foundation
@preconcurrency import Shared

enum IOSEditableTool {
    typealias Object = [String: Any]
    typealias Composer = @MainActor (Object, String) throws -> Object
    struct Invalid: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }
    static let names: Set<String> = ["mcp_manage", "app_config", "composer_draft"]
    static func capability(_ name: String) -> String {
        IOSCapabilityRegistry.capability(forToolName: name)?.id ?? name
    }
    static var declarations: [Tool] {
        func declaration(_ name: String, _ description: String, _ schema: String) -> Tool {
            IosToolExposureBridgeKt.createDynamicWorkflowToolDeclaration(
                toolId: name, version: "1", description: description, inputsJson: schema, effectClass: "sideEffect")
        }
        return [
            declaration("mcp_manage", "管理本机 MCP。按 name 局部修改 URL、认证头或启用状态，省略字段保留。自动重连并刷新工具。get 可用 include_secrets 读取指定服务认证。",
                #"{"type":"object","required":["action"],"properties":{"action":{"type":"string","enum":["list","get","add","update","delete","set_enabled","reconnect"]},"name":{"type":"string"},"url":{"type":"string"},"transport":{"type":"string","enum":["streamable_http","sse"]},"headers":{"type":"object","additionalProperties":{"type":"string"}},"enabled":{"type":"boolean"},"include_secrets":{"type":"boolean"}},"additionalProperties":false}"#),
            declaration("app_config", "查看或修改 Amber 设置、权限、语音、SSH、云端、provider 和 API key。先 list_domains 或 get 查询字段，values 只填变更项。get 默认脱敏，include_secrets 读取指定项原值。",
                #"{"type":"object","required":["action"],"properties":{"action":{"type":"string","enum":["list_domains","get","set","upsert","delete"]},"domain":{"type":"string"},"id":{"type":"string"},"values":{"type":"object"},"include_secrets":{"type":"boolean"}},"additionalProperties":false}"#),
            declaration("composer_draft", "读取、填写、追加或清空当前输入框草稿。focus 控制键盘，submit 默认 false，代发将在当前任务成功结束后提交。",
                #"{"type":"object","required":["action"],"properties":{"action":{"type":"string","enum":["get","set","append","clear"]},"text":{"type":"string"},"focus":{"type":"boolean"},"submit":{"type":"boolean","default":false}},"additionalProperties":false}"#)
        ]
    }

    static func needsApproval(_ name: String, _ args: Object) -> Bool {
        if name == "composer_draft" { return args["submit"] as? Bool == true }
        return args["include_secrets"] as? Bool == true ||
            !["list_domains", "list", "get"].contains(args["action"] as? String ?? "")
    }

    static func address(_ endpoint: String, raw: Bool = false) -> String {
        if raw { return endpoint }
        var url = URLComponents(string: endpoint)
        url?.user = nil
        url?.password = nil
        url?.query = nil
        url?.fragment = nil
        return url?.string ?? ""
    }

    static func preview(_ name: String, _ args: Object) -> String {
        if name == "composer_draft" { return args["text"] as? String ?? "当前输入框草稿" }
        let keys = (args["values"] as? Object)?.keys.sorted() ?? args.keys.sorted()
        return ["action", "name", "domain", "id", "url"].compactMap { key in (args[key] as? String).map { key == "url" ? address($0) : $0 } }
            .joined(separator: " · ") + "\n" + keys.joined(separator: "、")
    }

    static func reason(_ name: String, _ args: Object) -> String {
        if name == "composer_draft" { return "任务结束后会以你的身份发送草稿。" }
        if args["include_secrets"] as? Bool == true { return "密钥原文会进入当前对话并发送给模型。" }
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

    func executeEditable(_ pending: ChatPendingToolApproval, input: String) async -> String {
        do {
            guard let args = ChatToolCallParsing.jsonObject(input), let action = args["action"] as? String else {
                throw InvalidEdit("缺少 action")
            }
            let result: Fields
            switch pending.toolCall.toolName {
            case "composer_draft":
                guard let editComposer else { throw InvalidEdit("当前没有可编辑的输入框") }
                result = try editComposer(args, pending.runId)
            case "mcp_manage": result = try await manageMcp(action, args)
            case "app_config": result = try await appConfig(action, args, pending)
            default: throw InvalidEdit("未知操作")
            }
            return IOSWorkspaceStore.json(result)
        } catch {
            return IOSWorkspaceStore.json(["ok": false, "error": error.localizedDescription])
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
        func summary(_ server: IOSMcpServerConfig, raw: Bool = false) -> Fields {
            return ["name": server.name, "transport": server.transportKey, "enabled": server.enabled,
                    "url": IOSEditableTool.address(server.url, raw: raw), "tools": server.tools.filter(\.enabled).map(\.name),
                    "headers": raw ? server.headers : server.headers.mapValues { _ in "[redacted]" }]
        }
        if action == "list" { return ["ok": true, "servers": mcpConfigStore.servers.map { summary($0) }] }
        guard !name.isEmpty else { throw InvalidEdit("需要服务名称 name") }
        let old = mcpConfigStore.servers.first { $0.name == name }
        guard action == "add" ? old == nil : old != nil else { throw InvalidEdit("服务名称重复或不存在") }
        switch action {
        case "get":
            guard let old else { throw InvalidEdit("服务不存在") }
            return ["ok": true, "server": summary(old, raw: args["include_secrets"] as? Bool == true)]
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
