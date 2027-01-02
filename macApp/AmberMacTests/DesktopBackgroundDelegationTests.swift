#if DEBUG && canImport(Shared) && !AMBER_MAC_PREVIEW
import XCTest
@preconcurrency import Shared
@testable import AmberMac

@MainActor final class DesktopBackgroundDelegationTests: XCTestCase {
    private final class MockMCPTransport: IOSMcpHTTPTransport, @unchecked Sendable {
        let lock = NSLock()
        var listCalls = 0
        var toolCalls: [(String, [String: Any])] = []
        var toolNames: [(name: String, readOnly: Bool)] = [
            ("synara_read_task", true),
            ("synara_write_note", false)
        ]

        func sendJSONRPC(_ payload: [String: Any], to config: IOSMcpServerConfig) async throws -> IOSMcpHTTPResponse {
            let method = payload["method"] as? String ?? ""
            let id = payload["id"] ?? 1
            switch method {
            case "initialize":
                let body = #"{"jsonrpc":"2.0","id":\#(id),"result":{"protocolVersion":"2024-11-05","capabilities":{},"serverInfo":{"name":"SynaraMock","version":"1"}}}"#
                return IOSMcpHTTPResponse(status: 200, body: Data(body.utf8), headers: [:])
            case "tools/list":
                lock.withLock { listCalls += 1 }
                let toolsJSON = lock.withLock { toolNames }.map { item in
                    #"{"name":"\#(item.name)","description":"mock","annotations":{"readOnlyHint":\#(item.readOnly ? "true" : "false")}}"#
                }.joined(separator: ",")
                let body = #"{"jsonrpc":"2.0","id":\#(id),"result":{"tools":[\#(toolsJSON)]}}"#
                return IOSMcpHTTPResponse(status: 200, body: Data(body.utf8), headers: [:])
            case "tools/call":
                let params = payload["params"] as? [String: Any] ?? [:]
                let name = params["name"] as? String ?? ""
                let args = params["arguments"] as? [String: Any] ?? [:]
                lock.withLock { toolCalls.append((name, args)) }
                let body = #"{"jsonrpc":"2.0","id":\#(id),"result":{"content":[{"type":"text","text":"ok:\#(name)"}]}}"#
                return IOSMcpHTTPResponse(status: 200, body: Data(body.utf8), headers: [:])
            default:
                throw IOSMcpClientError.invalidResponse
            }
        }

        func sendJSONRPCNotification(_ payload: [String: Any], to config: IOSMcpServerConfig) async throws -> IOSMcpHTTPResponse {
            IOSMcpHTTPResponse(status: 202)
        }
    }

    private final class ScriptedModel: IOSAgentTextProvider, @unchecked Sendable {
        let lock = NSLock()
        var handler: @Sendable (_ users: [String], _ tools: [String], _ callIndex: Int) async throws -> UIMessage
        private var count = 0
        private(set) var recordedUsers: [[String]] = []
        private(set) var recordedToolNames: [[String]] = []

        init(handler: @escaping @Sendable (_ users: [String], _ tools: [String], _ callIndex: Int) async throws -> UIMessage) {
            self.handler = handler
        }

        func generateText(
            providerSetting: ProviderSetting,
            messages: [UIMessage],
            params: TextGenerationParams
        ) async throws -> MessageChunk {
            let users = messages
                .filter { $0.role == .user }
                .flatMap { $0.parts.compactMap { ($0 as? UIMessagePart.Text)?.text } }
            let toolNames = params.tools.map(\.name)
            let idx = lock.withLock { () -> Int in
                count += 1
                recordedUsers.append(users)
                recordedToolNames.append(toolNames)
                return count
            }
            let reply = try await handler(users, toolNames, idx)
            let finish = reply.parts.contains { $0 is UIMessagePart.Tool } ? "tool_calls" : "stop"
            return MessageChunk(
                id: UUID().uuidString,
                model: "mock",
                choices: [UIMessageChoice(index: 0, delta: nil, message: reply, finishReason: finish)],
                usage: nil
            )
        }
    }

    @MainActor private final class EmptyWatchSource: DesktopWatchSource {
        func receipt(for job: DesktopWatchBinding) -> DesktopWatchReceipt? { nil }
        func enqueue(_ request: DesktopWatchReceipt.Request, for watch: DesktopTaskWatch) {}
    }

    @MainActor private struct Harness {
        let root: URL
        let suite: String
        let defaults: UserDefaults
        let workspace: DesktopWorkspace
        let tasks: DesktopAgentTasks
        let mcp: DesktopMCPManager
        let mcpTransport: MockMCPTransport
        let provider: DesktopAgentProvider
        let origin: UUID

        func cleanup() {
            workspace.stopAll()
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }

        func waitUntil(timeout: Double = 5.0, _ predicate: @MainActor () -> Bool) async throws {
            let deadline = Date().addingTimeInterval(timeout)
            while Date() < deadline {
                if predicate() { return }
                try await Task.sleep(for: .milliseconds(15))
            }
            XCTAssertTrue(predicate(), "Timed out waiting for condition")
        }
    }

    private func makeHarness(
        model: ScriptedModel,
        autoDetachStep: Int = DesktopAgentRunLimits.defaultAutoDetachToolStep,
        subagentsEnabled: Bool = true
    ) throws -> Harness {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("amber-bg-del-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let suite = "amber.bg.del.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let credentials = DesktopMemoryCredentials()
        let settings = DesktopSettings(defaults: defaults, credentials: credentials)
        settings.backgroundAutoDetachToolStep = autoDetachStep
        var config = DesktopProviderConfiguration(
            name: "Stub", kind: .openAI, baseURL: "http://127.0.0.1:1/v1", modelID: "gpt-5.4"
        )
        config.models[0].contextWindowTokens = 128_000
        try settings.saveProvider(config, apiKey: "test-key")
        settings.selectModel(config.models[0].id)

        let storage = DesktopKMPConversationStorage(directory: root.appendingPathComponent("conversations", isDirectory: true))
        let files = DesktopWorkspaceFiles(
            directory: root.appendingPathComponent("files", isDirectory: true),
            locationsFile: root.appendingPathComponent("locations.json")
        )
        let knowledge = DesktopKnowledgeStore(directory: root.appendingPathComponent("knowledge", isDirectory: true))
        let tasks = DesktopAgentTasks(directory: root.appendingPathComponent("tasks", isDirectory: true), defaults: defaults)
        tasks.toolsEnabled = true
        tasks.subagentsEnabled = subagentsEnabled
        tasks.trustProfile = .fullAutonomy
        let mcpTransport = MockMCPTransport()
        let mcp = DesktopMCPManager(
            store: DesktopMCPStore(defaults: defaults, credentials: credentials),
            transportFactory: { _ in mcpTransport }
        )
        let kmp = DesktopKMPProvider(settings: settings)
        let collaborations = DesktopCollaborations(settings: settings, provider: kmp)
        let searchSettings = DesktopSearchSettings(defaults: defaults, credentials: credentials)
        let provider = DesktopAgentProvider(
            text: kmp,
            tasks: tasks,
            files: files,
            knowledge: knowledge,
            mcp: mcp,
            collaborations: collaborations,
            searchSettings: searchSettings
        )
        provider.testTransport = model
        let origin = UUID()
        let conv = DesktopConversation(id: origin, title: "主聊", messages: [])
        let workspace = DesktopWorkspace(
            settings: settings,
            storage: storage,
            provider: provider,
            initialConversations: [conv],
            files: files,
            agentTasks: tasks,
            knowledge: knowledge,
            mcp: mcp,
            collaborations: collaborations,
            searchSettings: searchSettings
        )
        let schedulesDir = root.appendingPathComponent("schedules", isDirectory: true)
        let scheduler = DesktopScheduler(
            store: DesktopScheduleStore(directory: schedulesDir),
            defaults: defaults,
            runner: { _, _ in fatalError("unexpected schedule run") },
            timerEnabled: false
        )
        workspace.scheduler = scheduler
        provider.scheduler = scheduler
        provider.controlWorkspace = workspace
        workspace.attachTaskWatches(DesktopTaskWatches(
            directory: schedulesDir,
            deviceID: "mac-test",
            tasks: tasks,
            source: EmptyWatchSource()
        ))
        return Harness(
            root: root, suite: suite, defaults: defaults, workspace: workspace,
            tasks: tasks, mcp: mcp, mcpTransport: mcpTransport, provider: provider, origin: origin
        )
    }

    /// Casual chat (0 tools) and 1-step tool answers stay in foreground and never spawn background runs.
    func testCasualChatAndOneStepToolStayInForeground() async throws {
        let bridge = DesktopProviderBridge.shared
        let model = ScriptedModel { _, _, callIndex in
            if callIndex == 1 {
                return try XCTUnwrap(bridge.messages(json: DesktopJSON.encode([
                    DesktopMessage(role: .assistant, text: "吃碗热汤面吧。")
                ])).first)
            }
            if callIndex == 2 {
                return try bridge.toolInvocation(callId: "one-step-time", name: DesktopCurrentTime.toolName, arguments: "{}")
            }
            return try XCTUnwrap(bridge.messages(json: DesktopJSON.encode([
                DesktopMessage(role: .assistant, text: "一步查好了，现在是工作时间。")
            ])).first)
        }
        let h = try makeHarness(model: model)
        defer { h.cleanup() }

        h.workspace.draft = "晚上吃啥？"
        h.workspace.send()
        try await h.waitUntil { !h.workspace.isGenerating }
        XCTAssertTrue(h.tasks.records.allSatisfy { $0.background == nil }, "纯闲聊不得转后台")

        h.workspace.draft = "现在几点？"
        h.workspace.send()
        try await h.waitUntil { !h.workspace.isGenerating }
        XCTAssertTrue(h.tasks.records.allSatisfy { $0.background == nil }, "一步工具即可答复的任务应留在前台")
        XCTAssertTrue(h.workspace.selectedConversation?.messages.last?.text.contains("一步查好了") == true)
    }

    /// Multi-step tool work automatically detaches at Step 2 (configurable threshold) and frees the foreground slot.
    func testMultiStepWorkAutoDetachesAtStepTwoAndSupportsConfigurableThreshold() async throws {
        let bridge = DesktopProviderBridge.shared
        let gate = NSLock()
        nonisolated(unsafe) var holdBackground = true
        let model = ScriptedModel { users, _, callIndex in
            if users.contains(where: { $0.contains("顺便打个招呼") }) {
                return try XCTUnwrap(bridge.messages(json: DesktopJSON.encode([
                    DesktopMessage(role: .assistant, text: "嗨，主会话照常聊！")
                ])).first)
            }
            switch callIndex {
            case 1:
                return try bridge.toolInvocation(callId: "s1", name: DesktopCurrentTime.toolName, arguments: "{}")
            case 2:
                return try bridge.toolInvocation(callId: "s2", name: "todo_list", arguments: "{}")
            default:
                while gate.withLock({ holdBackground }) {
                    try await Task.sleep(for: .milliseconds(15))
                }
                return try XCTUnwrap(bridge.messages(json: DesktopJSON.encode([
                    DesktopMessage(role: .assistant, text: "两步后台活全部干完了。")
                ])).first)
            }
        }
        let h = try makeHarness(model: model, autoDetachStep: 2)
        defer {
            gate.withLock { holdBackground = false }
            h.cleanup()
        }

        h.workspace.draft = "先看时间再核对待办"
        h.workspace.send()

        // Step 2 must auto-detach to background and release the foreground slot!
        try await h.waitUntil {
            h.workspace.activeTasks.isEmpty && h.tasks.records.contains { $0.background != nil }
        }
        XCTAssertTrue(h.workspace.canStartNewTaskImmediately(in: h.origin), "转后台后主会话应立即可聊")

        // Send a normal chat message in main conversation while background is running.
        h.workspace.draft = "顺便打个招呼"
        h.workspace.send()
        try await h.waitUntil {
            h.workspace.activeTasks.isEmpty
                && h.workspace.selectedConversation?.messages.contains(where: { $0.text.contains("主会话照常聊") }) == true
        }
        // Normal main chat message MUST NOT be injected into background task's notes!
        let bgTask = try XCTUnwrap(h.tasks.records.first { $0.background != nil })
        XCTAssertTrue(bgTask.background?.notes.isEmpty ?? false, "主会话普通新消息默认当聊天回答，绝不自动送进后台")

        gate.withLock { holdBackground = false }
        try await h.waitUntil {
            h.workspace.backgroundConsumers.isEmpty
                && h.workspace.selectedConversation?.messages.contains(where: { $0.text.contains("两步后台活全部干完了") }) == true
        }

        // Verify threshold is adjustable via app_config("execution") and persisted.
        let res = try await h.workspace.manageAppConfig(
            domain: "execution",
            action: "set",
            arguments: ["key": "backgroundAutoDetachToolStep", "value": 0]
        )
        XCTAssertEqual(res["ok"] as? Bool, true)
        XCTAssertEqual(h.workspace.settings.backgroundAutoDetachToolStep, 0)
        let reloaded = DesktopSettings(defaults: h.defaults, credentials: DesktopMemoryCredentials())
        XCTAssertEqual(reloaded.backgroundAutoDetachToolStep, 0)
    }

    /// Background agent reports completed stages via `task_watch(action: "progress")`;
    /// each stage posts a standalone `.complete` bubble to main chat without editing prior bubbles.
    func testBackgroundStageProgressPostsStandaloneFinalBubbles() async throws {
        let bridge = DesktopProviderBridge.shared
        let model = ScriptedModel { _, tools, callIndex in
            switch callIndex {
            case 1:
                return try bridge.toolInvocation(callId: "st-1", name: DesktopCurrentTime.toolName, arguments: "{}")
            case 2:
                return try bridge.toolInvocation(callId: "st-2", name: "todo_list", arguments: "{}")
            case 3:
                XCTAssertTrue(tools.contains(DesktopTaskWatchTool.name), "转后台后应保留并暴露 task_watch 汇报能力")
                return try bridge.toolInvocation(
                    callId: "st-prog-1",
                    name: DesktopTaskWatchTool.name,
                    arguments: #"{"action":"progress","text":"第一阶段完成：已整理完基础数据。"}"#
                )
            case 4:
                return try bridge.toolInvocation(
                    callId: "st-prog-2",
                    name: DesktopTaskWatchTool.name,
                    arguments: #"{"action":"progress","text":"第二阶段完成：核对无误，准备收尾。"}"#
                )
            default:
                return try XCTUnwrap(bridge.messages(json: DesktopJSON.encode([
                    DesktopMessage(role: .assistant, text: "全部阶段已完成，这是最终总结。")
                ])).first)
            }
        }
        let h = try makeHarness(model: model, autoDetachStep: 2)
        defer { h.cleanup() }

        h.workspace.draft = "分阶段整理并汇报"
        h.workspace.send()

        try await h.waitUntil {
            h.workspace.backgroundConsumers.isEmpty
                && h.workspace.selectedConversation?.messages.contains(where: { $0.text.contains("最终总结") }) == true
        }
        let assistantMessages = (h.workspace.selectedConversation?.messages ?? []).filter { $0.role == .assistant }
        let stage1 = assistantMessages.first { $0.text == "第一阶段完成：已整理完基础数据。" }
        let stage2 = assistantMessages.first { $0.text == "第二阶段完成：核对无误，准备收尾。" }
        let finalMsg = assistantMessages.first { $0.text.contains("最终总结") }
        XCTAssertNotNil(stage1)
        XCTAssertNotNil(stage2)
        XCTAssertNotNil(finalMsg)
        XCTAssertEqual(stage1?.state, .complete)
        XCTAssertEqual(stage2?.state, .complete)
        XCTAssertEqual(finalMsg?.state, .complete)
        XCTAssertEqual(Set([stage1?.id, stage2?.id, finalMsg?.id].compactMap { $0 }).count, 3,
                       "每条阶段汇报和最终结果都必须是独立终态气泡，绝不在旧气泡内续写")
    }

    /// Reproduces 47911BCA-CC11-4A5A-827A-4F00A82E40EC.json:
    /// 1) 0-arg tools (`mcp_list`, `list_agents`, `workspace_file_list`) with empty string `""` input succeed in background.
    /// 2) Background `mcp_call_tool` auto-connects an enabled uncached MCP server instead of failing with "后台未发现可用的 MCP 工具".
    /// 3) Background executor exposes foreground work tools (`subagent_dispatch`, `todo_list`, `leave_note`, `bot_list`, `mcp_list`, `workspace_file_list`).
    func testBackgroundZeroArgToolsAndUncachedMCPAutoConnectSucceed() async throws {
        let bridge = DesktopProviderBridge.shared
        let model = ScriptedModel { _, _, _ in
            try XCTUnwrap(bridge.messages(json: DesktopJSON.encode([DesktopMessage(role: .assistant, text: "ok")])).first)
        }
        let h = try makeHarness(model: model)
        defer { h.cleanup() }

        // Add an enabled MCP server WITHOUT calling mcp.connect() first (empty cached tools list).
        var server = DesktopMCPServer()
        server.name = "Synara"
        server.url = "https://synara.example.com/mcp"
        try h.mcp.store.upsert(server)
        XCTAssertFalse(h.mcp.hasDiscoveredTool("synara_read_task", serverID: server.id))

        let bgSession = UUID()
        let dir = try await h.workspace.files.commandDirectory(conversationID: h.origin)
        try h.workspace.files.locations.bindExternal(dir, to: bgSession)
        let bgID = try await h.tasks.begin(conversationID: bgSession, title: "后台工具一致性验证", source: .background, cancel: {})
        let originID = h.origin
        let saved = try await h.tasks.journal.change(bgID) {
            $0.background = DesktopBackgroundWork(
                origin: originID, request: "核对后台工具",
                deadline: Date().addingTimeInterval(600), maxRounds: 8, tools: true
            )
        }
        h.tasks.publish(saved)

        // Verify background context exposes foreground work tools while keeping restricted control tools hidden.
        let bgContext = h.workspace.backgroundToolRunContext(
            sessionID: bgSession,
            originConversationID: h.origin,
            backgroundRunID: bgID,
            toolsEnabled: true
        )
        let bgExecutor = try h.provider.standaloneExecutor(id: bgID, context: bgContext)
        let bgNames = Set(bgExecutor.currentDeclarations.map(\.name))
        for expected in ["mcp_list", "mcp_call_tool", "workspace_file_list", "list_agents",
                         "subagent_dispatch", "todo_list", "leave_note", "bot_list", DesktopTaskWatchTool.name] {
            XCTAssertTrue(bgNames.contains(expected), "后台应提供与前台一致的工作工具: \(expected)")
        }
        for restricted in ["app_config", "data_manage", "runtime_status", "history_search", "history_fetch"] {
            XCTAssertFalse(bgNames.contains(restricted), "后台隐私/控制边界不得放宽: \(restricted)")
        }

        // Empty-string arguments `""` (SHA256 = e3b0c44...) must succeed for mcp_list, list_agents, workspace_file_list!
        for toolName in ["mcp_list", "list_agents", "workspace_file_list"] {
            let outcome = try await h.provider.executeToolForTesting(
                runID: bgID,
                owner: bgSession,
                name: toolName,
                argumentsJSON: "",
                callID: "empty-\(toolName)",
                approvalPolicy: .inheritingSession(h.origin),
                isBackgroundTask: true
            )
            XCTAssertTrue(outcome.succeeded, "\(toolName) 传入空串参数时必须成功，实际: \(outcome.message)")
        }

        // Background mcp_call_tool against an enabled uncached server must connect on demand and succeed!
        let callOutcome = try await h.provider.executeToolForTesting(
            runID: bgID,
            owner: bgSession,
            name: "mcp_call_tool",
            argumentsJSON: #"{"server_id":"\#(server.id.uuidString)","name":"synara_read_task","arguments":{"id":"t1"}}"#,
            callID: "bg-mcp-read",
            approvalPolicy: .inheritingSession(h.origin),
            isBackgroundTask: true
        )
        XCTAssertTrue(callOutcome.succeeded, "后台调用已启用但尚未缓存目录的 MCP 只读工具应自动发现并成功: \(callOutcome.message)")
        XCTAssertTrue(callOutcome.message.contains("ok:synara_read_task"))
        XCTAssertEqual(h.mcpTransport.lock.withLock { h.mcpTransport.listCalls }, 1)

        await h.tasks.finish(bgID, status: .completed)
    }

    /// Reproduces the same-turn foreground read bug: when a mixed turn already spawned a background fragment
    /// for `source.id`, a subsequent foreground read-only `synara_read_task` MUST NOT be blocked with
    /// "委托已有独立任务，本次未另行派发。只答聊天。".
    func testSameTurnForegroundReadOnlyMCPNotBlockedByExistingBackground() async throws {
        let bridge = DesktopProviderBridge.shared
        let serverIDHolder = NSLock()
        nonisolated(unsafe) var serverID = UUID()
        nonisolated(unsafe) var fgStep = 0
        let work = "整理长任务报告"
        let model = ScriptedModel { users, _, _ in
            if !users.contains(where: { $0.contains("顺便查一下") }) {
                return try XCTUnwrap(bridge.messages(json: DesktopJSON.encode([
                    DesktopMessage(role: .assistant, text: "后台报告已完成。")
                ])).first)
            }
            let (sid, step) = serverIDHolder.withLock { () -> (UUID, Int) in
                fgStep += 1
                return (serverID, fgStep)
            }
            switch step {
            case 1:
                return try bridge.toolInvocation(callId: "m-ts", name: "tool_search", arguments: #"{"query":"mcp_call_tool","limit":3}"#)
            case 2:
                return try bridge.toolInvocation(
                    callId: "m-r1",
                    name: "mcp_call_tool",
                    arguments: #"{"server_id":"\#(sid.uuidString)","name":"synara_read_task","arguments":{"id":"a"}}"#
                )
            case 3:
                return try bridge.toolInvocation(
                    callId: "m-split",
                    name: DesktopTaskWatchTool.name,
                    arguments: try DesktopJSON.encode(["action": "background", "text": work])
                )
            case 4:
                // Foreground subsequent read-only MCP call on the SAME server after background fragment exists!
                return try bridge.toolInvocation(
                    callId: "m-r2",
                    name: "mcp_call_tool",
                    arguments: #"{"server_id":"\#(sid.uuidString)","name":"synara_read_task","arguments":{"id":"b"}}"#
                )
            default:
                return try XCTUnwrap(bridge.messages(json: DesktopJSON.encode([
                    DesktopMessage(role: .assistant, text: "前台两次读取都拿到了。")
                ])).first)
            }
        }
        let h = try makeHarness(model: model, autoDetachStep: 2)
        defer { h.cleanup() }

        var server = DesktopMCPServer()
        server.name = "Synara"
        server.url = "https://synara.example.com/mcp"
        try h.mcp.store.upsert(server)
        try await h.mcp.connect(id: server.id)
        serverIDHolder.withLock { serverID = server.id }

        h.workspace.draft = "\(work)，另外顺便查一下这两条记录"
        h.workspace.send()

        try await h.waitUntil {
            h.workspace.activeTasks.isEmpty
                && h.workspace.backgroundConsumers.isEmpty
                && h.workspace.selectedConversation?.messages.contains(where: { $0.text.contains("前台两次读取都拿到了") }) == true
        }
        let readCalls = h.mcpTransport.lock.withLock { h.mcpTransport.toolCalls.filter { $0.0 == "synara_read_task" } }
        XCTAssertEqual(readCalls.count, 2, "同一轮前台后续只读 MCP 读取不得被『委托已有独立任务』误拦")
        let allToolOutputs = (h.workspace.selectedConversation?.messages ?? []).flatMap(\.tools).map(\.output)
        XCTAssertFalse(allToolOutputs.contains(where: { $0.contains("委托已有独立任务") }),
                       "只读查询不应返回『委托已有独立任务』: \(allToolOutputs)")
    }

    /// While a background task runs, normal main-chat messages answer as chat,
    /// and an explicit user instruction targeting the background task routes via `task_watch(supplement)`.
    func testExplicitTargetInMainChatRoutesSupplementIntoBackground() async throws {
        let bridge = DesktopProviderBridge.shared
        let gate = NSLock()
        nonisolated(unsafe) var bgStep = 0
        nonisolated(unsafe) var holdBackground = true
        nonisolated(unsafe) var sentSupplement = false
        nonisolated(unsafe) var receivedSupplementInBackground = false
        nonisolated(unsafe) var routedTaskID = ""
        let model = ScriptedModel { users, _, _ in
            if users.contains(where: { $0.contains("给后台那个任务补充") }) {
                let (tid, shouldSend) = gate.withLock { () -> (String, Bool) in
                    if !sentSupplement && !routedTaskID.isEmpty {
                        sentSupplement = true
                        return (routedTaskID, true)
                    }
                    return (routedTaskID, false)
                }
                if shouldSend && users.contains(where: { $0.contains("[进行中的后台任务]") }) {
                    return try bridge.toolInvocation(
                        callId: "sup-explicit",
                        name: DesktopTaskWatchTool.name,
                        arguments: #"{"action":"supplement","taskID":"\#(tid)","text":"顺便核对一下日志"}"#
                    )
                }
                return try XCTUnwrap(bridge.messages(json: DesktopJSON.encode([
                    DesktopMessage(role: .assistant, text: "已经把补充转给后台任务了。")
                ])).first)
            }
            if users.contains(where: { $0.contains("今天天气不错") }) {
                return try XCTUnwrap(bridge.messages(json: DesktopJSON.encode([
                    DesktopMessage(role: .assistant, text: "确实很舒服！")
                ])).first)
            }
            let step = gate.withLock { () -> Int in
                bgStep += 1
                return bgStep
            }
            switch step {
            case 1:
                return try bridge.toolInvocation(callId: "bg-r1", name: DesktopCurrentTime.toolName, arguments: "{}")
            case 2:
                return try bridge.toolInvocation(callId: "bg-r2", name: "todo_list", arguments: "{}")
            default:
                if users.contains(where: { $0.contains("顺便核对一下日志") }) {
                    gate.withLock { receivedSupplementInBackground = true }
                    return try XCTUnwrap(bridge.messages(json: DesktopJSON.encode([
                        DesktopMessage(role: .assistant, text: "后台已收到补充并核对完日志。")
                    ])).first)
                }
                while gate.withLock({ holdBackground }) {
                    try await Task.sleep(for: .milliseconds(15))
                }
                return try XCTUnwrap(bridge.messages(json: DesktopJSON.encode([
                    DesktopMessage(role: .assistant, text: "后台正常完成。")
                ])).first)
            }
        }
        let h = try makeHarness(model: model, autoDetachStep: 2)
        defer {
            gate.withLock { holdBackground = false }
            h.cleanup()
        }

        h.workspace.draft = "查一下时间和待办再整理"
        h.workspace.send()
        try await h.waitUntil {
            h.workspace.activeTasks.isEmpty && h.tasks.records.contains { $0.background != nil }
        }
        let bgID = try XCTUnwrap(h.tasks.records.first { $0.background != nil }?.id)
        gate.withLock { routedTaskID = bgID.uuidString }

        // 1. Ordinary chat message -> answered directly as chat, never sent to background.
        h.workspace.draft = "今天天气不错"
        h.workspace.send()
        try await h.waitUntil {
            h.workspace.activeTasks.isEmpty
                && h.workspace.selectedConversation?.messages.contains(where: { $0.text.contains("确实很舒服") }) == true
        }
        XCTAssertTrue(h.tasks.records.first(where: { $0.id == bgID })?.background?.notes.isEmpty ?? false)

        // 2. Explicit reference to background task -> routed via task_watch(supplement) and wakes background!
        h.workspace.draft = "给后台那个任务补充：顺便核对一下日志"
        h.workspace.send()
        try await h.waitUntil {
            gate.withLock { receivedSupplementInBackground }
        }
        gate.withLock { holdBackground = false }
        try await h.waitUntil {
            h.workspace.activeTasks.isEmpty
                && h.workspace.backgroundConsumers.isEmpty
                && h.workspace.selectedConversation?.messages.contains(where: { $0.text.contains("后台已收到补充") }) == true
        }
        XCTAssertTrue(
            h.workspace.selectedConversation?.messages.contains(where: { $0.text.contains("后台已收到补充") }) == true,
            "明确指向后台任务时应把补充送进后台并在结果中生效"
        )
    }
}
#endif
