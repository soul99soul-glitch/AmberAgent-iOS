#if DEBUG && canImport(Shared) && !AMBER_MAC_PREVIEW
import XCTest
@preconcurrency import Shared
@testable import AmberMac

@MainActor final class DesktopBackgroundDelegationTests: XCTestCase {
    private final class MockMCPTransport: IOSMcpHTTPTransport, @unchecked Sendable {
        let lock = NSLock()
        var initCalls = 0
        var listCalls = 0
        var connectDelayMs = 0
        var toolCalls: [(String, [String: Any])] = []
        var toolNames: [(name: String, readOnly: Bool)] = [
            ("synara_read_task", true),
            ("synara_write_note", false)
        ]

        func sendJSONRPC(_ payload: [String: Any], to config: IOSMcpServerConfig) async throws -> IOSMcpHTTPResponse {
            let method = payload["method"] as? String ?? ""
            let id = payload["id"] ?? 1
            let delayMs = lock.withLock { connectDelayMs }
            switch method {
            case "initialize":
                if delayMs > 0 { try await Task.sleep(for: .milliseconds(delayMs)) }
                lock.withLock { initCalls += 1 }
                let body = #"{"jsonrpc":"2.0","id":\#(id),"result":{"protocolVersion":"2024-11-05","capabilities":{},"serverInfo":{"name":"SynaraMock","version":"1"}}}"#
                return IOSMcpHTTPResponse(status: 200, body: Data(body.utf8), headers: [:])
            case "tools/list":
                if delayMs > 0 { try await Task.sleep(for: .milliseconds(delayMs)) }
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

    private final class RelayMockTokens: DesktopCloudTokenStore, @unchecked Sendable {
        private let lock = NSLock()
        private var map: [String: String] = [:]
        func load(key: String) -> String? { lock.withLock { map[key] } }
        @discardableResult func store(key: String, value: String) -> Bool { lock.withLock { map[key] = value }; return true }
        @discardableResult func delete(key: String) -> Bool { lock.withLock { map.removeValue(forKey: key) != nil } }
    }

    private final class BackgroundRelayStubProtocol: URLProtocol, @unchecked Sendable {
        private static let lock = NSLock()
        private nonisolated(unsafe) static var handler: (@Sendable (URLRequest, Data?) -> (Int, Data))?

        static func setHandler(_ fn: (@Sendable (URLRequest, Data?) -> (Int, Data))?) {
            lock.withLock { handler = fn }
        }

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            var bodyData = request.httpBody
            if bodyData == nil, let stream = request.httpBodyStream {
                stream.open()
                defer { stream.close() }
                var data = Data()
                var buffer = [UInt8](repeating: 0, count: 4096)
                while stream.hasBytesAvailable {
                    let count = stream.read(&buffer, maxLength: buffer.count)
                    if count <= 0 { break }
                    data.append(buffer, count: count)
                }
                bodyData = data
            }
            let fn = Self.lock.withLock { Self.handler }
            let (status, payload) = fn?(request, bodyData) ?? (404, Data())
            let response = HTTPURLResponse(
                url: request.url ?? URL(string: "http://127.0.0.1")!,
                statusCode: status,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: payload)
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}
    }

    /// P1-1: After auto-detaching to background, cross-device `send_to_device` binds both
    /// `CrossDeviceEgressAuthorization` and `sourceConversationId` to `work.origin` (not the ephemeral session),
    /// so the remote `return_result` handoff writes directly back to the original conversation.
    func testBackgroundCrossDeviceRelayBindsToOriginAndReceivesReturnReceipt() async throws {
        let bridge = DesktopProviderBridge.shared
        let postedLock = NSLock()
        nonisolated(unsafe) var postedBodies: [[String: Any]] = []
        nonisolated(unsafe) var sendToolOutput = ""

        BackgroundRelayStubProtocol.setHandler { req, body in
            if req.httpMethod == "POST", req.url?.path == "/v2/handoff",
               let body, let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any] {
                postedLock.withLock { postedBodies.append(obj) }
                let reply: [String: Any] = [
                    "id": "hnd_bg_1",
                    "kind": obj["kind"] as? String ?? "continue",
                    "roundtripId": obj["roundtripId"] as? String ?? "rt_bg_1",
                    "autoReturn": obj["autoReturn"] as? Bool ?? true,
                    "sourceDeviceId": "mac-self",
                    "sourceDeviceName": "My Mac",
                    "sourcePlatform": "macos",
                    "targetDeviceId": obj["targetDeviceId"] as? String ?? "mac-remote",
                    "summary": obj["summary"] as? String ?? "",
                    "createdAtMs": 10_000,
                    "expiresAtMs": 9_999_999_999_000
                ]
                return (201, (try? JSONSerialization.data(withJSONObject: reply)) ?? Data())
            }
            return (404, Data())
        }
        defer { BackgroundRelayStubProtocol.setHandler(nil) }

        let model = ScriptedModel { _, _, callIndex in
            switch callIndex {
            case 1:
                return try bridge.toolInvocation(callId: "cd-1", name: DesktopCurrentTime.toolName, arguments: "{}")
            case 2:
                return try bridge.toolInvocation(
                    callId: "cd-2",
                    name: DesktopCrossDevicePhase2ToolNames.sendToDevice,
                    arguments: #"{"deviceId":"mac-remote","message":"请另一台 Mac 帮我导出构建日志"}"#
                )
            default:
                return try XCTUnwrap(bridge.messages(json: DesktopJSON.encode([
                    DesktopMessage(role: .assistant, text: "已发给远程 Mac，等待回执。")
                ])).first)
            }
        }
        let h = try makeHarness(model: model, autoDetachStep: 2)
        defer { h.cleanup() }

        let tokens = RelayMockTokens()
        tokens.store(key: "cloudSelf.deviceToken", value: "test-token")
        let connection = DesktopCloudConnection(
            gatewayId: "gw-bg", name: "Cloud", addrs: ["127.0.0.1"], port: 47821, fingerprint: "fp", deviceId: "mac-self"
        )
        h.defaults.set(try JSONEncoder().encode(connection), forKey: "desktop.cloudSelf.connection.v1")
        let cloud = DesktopCloudSelfStore(
            settings: h.workspace.settings,
            searchSettings: h.workspace.searchSettings,
            defaults: h.defaults,
            tokens: tokens,
            autoStartDeviceToolLoop: false
        )
        cloud.client = DesktopCloudClient(
            addrs: ["127.0.0.1"], port: 47821, fingerprint: "fp", token: "test-token",
            protocolClasses: [BackgroundRelayStubProtocol.self]
        )
        cloud.pairedDevicesCapabilities = [
            .init(deviceId: "mac-self", deviceName: "My Mac", platform: "macos", protocol: "v2", appVersion: "2.9.0", tools: [], consent: [:], live: true, updatedAtMs: 1_000),
            .init(deviceId: "mac-remote", deviceName: "Mac Studio", platform: "macos", protocol: "v2", appVersion: "2.9.0", tools: [], consent: [:], live: true, updatedAtMs: 2_000),
        ]
        h.workspace.cloudSelf = cloud

        h.workspace.draft = "先看时间，再让 Mac Studio 帮我导出构建日志"
        h.workspace.send()

        try await h.waitUntil {
            h.workspace.backgroundConsumers.isEmpty && h.tasks.records.contains(where: { $0.background != nil && $0.status == .completed })
        }

        let bodies = postedLock.withLock { postedBodies }
        XCTAssertEqual(bodies.count, 1, "后台 send_to_device 应通过授权校验并成功发出跨端请求")
        let sentBody = try XCTUnwrap(bodies.first)
        let originHex = h.origin.uuidString.lowercased()
        let bgRecord = try XCTUnwrap(h.tasks.records.first { $0.background != nil })
        let bgSessionHex = bgRecord.conversationID.uuidString.lowercased()
        XCTAssertNotEqual(bgSessionHex, originHex)
        XCTAssertEqual(sentBody["sourceConversationId"] as? String, originHex,
                       "后台跨端请求必须绑定真实发起会话 origin，绝不能绑到临时后台 session")
        let roundtripId = try XCTUnwrap(sentBody["roundtripId"] as? String)
        _ = sendToolOutput

        // Simulate remote device sending back return_result to sourceConversationId.
        let returnHandoff = DesktopUnifiedHandoffItem(
            id: "hoff-ret-bg-1",
            kind: "return_result",
            roundtripId: roundtripId,
            sourceConversationId: originHex,
            targetConversationId: sentBody["sourceConversationId"] as? String,
            title: "构建日志导出完成",
            summary: "已导出构建日志",
            messages: [CrossDeviceHandoffMessage(role: "assistant", text: "Mac Studio 已完成日志导出，无报错。")],
            sourceDeviceId: "mac-remote",
            sourceDeviceName: "Mac Studio",
            sourcePlatform: "macos",
            targetDeviceId: "mac-self",
            createdAtMs: 12_000,
            expiresAtMs: 9_999_999_999_000
        )
        let applied = await h.workspace.applyReturnResultHandoff(returnHandoff)
        XCTAssertTrue(applied, "远端 return_result 回执必须成功写回原发起会话")
        let originMessages = h.workspace.conversations.first(where: { $0.id == h.origin })?.messages ?? []
        XCTAssertTrue(
            originMessages.contains(where: { $0.remoteSourceLabel == "Mac Studio" && $0.text.contains("已完成日志导出") }),
            "原主会话应收到带来源署名的远端回执消息"
        )
    }

    /// P1-3: If tool permissions are disabled mid-handoff after detach commits, the call MUST NOT fall back
    /// to the foreground executor; and if a tool is unsupported in background before detach, it stays foreground.
    func testAutoDetachNeverFallsBackToForegroundWhenPermissionsRevokedMidHandoff() async throws {
        let bridge = DesktopProviderBridge.shared
        let model = ScriptedModel { _, _, callIndex in
            switch callIndex {
            case 1:
                return try bridge.toolInvocation(callId: "p13-1", name: DesktopCurrentTime.toolName, arguments: "{}")
            case 2:
                return try bridge.toolInvocation(
                    callId: "p13-2",
                    name: "todo_add",
                    arguments: #"{"title":"不应该在前台执行的待办","kind":"suggested"}"#
                )
            default:
                return try XCTUnwrap(bridge.messages(json: DesktopJSON.encode([
                    DesktopMessage(role: .assistant, text: "已收到拒绝结果。")
                ])).first)
            }
        }
        let h = try makeHarness(model: model, autoDetachStep: 2)
        defer { h.cleanup() }

        // Revoke toolsEnabled right during the handoff window (after detach journal write, before executeCore).
        h.workspace.beforeHandoffCommit = {
            h.tasks.toolsEnabled = false
        }

        h.workspace.draft = "先看时间再创建待办"
        h.workspace.send()

        try await h.waitUntil {
            h.workspace.activeTasks.isEmpty
                && h.workspace.backgroundConsumers.isEmpty
                && h.tasks.records.contains(where: { $0.background != nil && $0.status == .completed })
        }
        XCTAssertTrue(h.workspace.personalTodos.state.items.isEmpty,
                      "转后台后若工具权限已关闭，绝不能回落前台执行 todo_add")
    }

    /// P1-3 (part 2): When Step 2 calls a tool absent from the background catalog (e.g., `cloud_storyline_manage`
    /// when background cannot construct its storyline tool), `autoDetachIfNeeded` pre-checks and stays foreground
    /// instead of detaching the run and then falling back to the foreground executor.
    func testAutoDetachSkipsWhenSecondStepToolAbsentFromBackgroundCatalog() async throws {
        let bridge = DesktopProviderBridge.shared
        let model = ScriptedModel { _, _, callIndex in
            switch callIndex {
            case 1:
                return try bridge.toolInvocation(callId: "p13b-1", name: DesktopCurrentTime.toolName, arguments: "{}")
            case 2:
                return try bridge.toolInvocation(
                    callId: "p13b-2",
                    name: DesktopStorylineTool.name,
                    arguments: #"{"action":"list"}"#
                )
            default:
                return try XCTUnwrap(bridge.messages(json: DesktopJSON.encode([
                    DesktopMessage(role: .assistant, text: "已处理完云端关注查询。")
                ])).first)
            }
        }
        let h = try makeHarness(model: model, autoDetachStep: 2)
        defer { h.cleanup() }

        let tokens = RelayMockTokens()
        tokens.store(key: "cloudSelf.deviceToken", value: "test-token")
        let connection = DesktopCloudConnection(
            gatewayId: "gw-s", name: "Cloud", addrs: ["127.0.0.1"], port: 47821, fingerprint: "fp", deviceId: "mac-self"
        )
        h.defaults.set(try JSONEncoder().encode(connection), forKey: "desktop.cloudSelf.connection.v1")
        let cloud = DesktopCloudSelfStore(
            settings: h.workspace.settings,
            searchSettings: h.workspace.searchSettings,
            defaults: h.defaults,
            tokens: tokens,
            autoStartDeviceToolLoop: false
        )
        h.workspace.cloudSelf = cloud

        // Clear workspace.cloudSelf right after turn starts so foreground declarations have `cloud_storyline_manage`,
        // while background catalog (`makeBackgroundContext`) cannot construct `DesktopStorylineTool`.
        let detachAttempted = NSLock()
        nonisolated(unsafe) var sawBeforeHandoff = false
        h.workspace.beforeHandoffCommit = {
            detachAttempted.withLock { sawBeforeHandoff = true }
        }
        h.workspace.draft = "先看时间再查云端关注线"
        h.workspace.send()
        // Wait until Step 1's turn has started and foreground context was built, then remove cloudSelf before Step 2.
        try await h.waitUntil { !h.workspace.activeTasks.isEmpty }
        h.workspace.cloudSelf = nil

        try await h.waitUntil { h.workspace.activeTasks.isEmpty && h.workspace.backgroundConsumers.isEmpty }
        XCTAssertFalse(detachAttempted.withLock { sawBeforeHandoff },
                       "第二步工具不在后台目录中时，交接前检查应阻止转后台，避免出现已转后台却回落前台的分裂状态")
        XCTAssertTrue(h.tasks.records.allSatisfy { $0.background == nil })
    }

    /// P1-4 (by design + isolation): Two independent background tasks under the same origin isolate
    /// their own background-spawned collaborations from each other, while inheriting origin's collaborations
    /// just like foreground.
    func testTwoIndependentBackgroundTasksIsolateTheirCollaborations() async throws {
        let bridge = DesktopProviderBridge.shared
        let model = ScriptedModel { _, _, _ in
            try XCTUnwrap(bridge.messages(json: DesktopJSON.encode([DesktopMessage(role: .assistant, text: "ok")])).first)
        }
        let h = try makeHarness(model: model)
        defer { h.cleanup() }

        let sessionA = UUID()
        let sessionB = UUID()
        let bgIDB = try await h.tasks.begin(conversationID: sessionB, title: "后台任务 B", source: .background, cancel: {})

        let collabFromA = try h.workspace.collaborations.startSubagents(
            parentConversationID: sessionA,
            objective: "财务审计（任务 A 专属）",
            members: [.init(name: "审计员", rolePrompt: "分析财务", modelID: nil)]
        )
        let collabFromOrigin = try h.workspace.collaborations.startSubagents(
            parentConversationID: h.origin,
            objective: "主聊协作",
            members: [.init(name: "研究员", rolePrompt: "整理主聊资料", modelID: nil)]
        )
        defer {
            h.workspace.collaborations.cancel(collabFromA)
            h.workspace.collaborations.cancel(collabFromOrigin)
        }

        let listOut = try await h.provider.executeToolForTesting(
            runID: bgIDB,
            owner: sessionB,
            name: "list_agents",
            argumentsJSON: "{}",
            callID: "bg-b-list",
            approvalPolicy: .inheritingSession(h.origin),
            isBackgroundTask: true
        )
        XCTAssertTrue(listOut.succeeded)
        XCTAssertFalse(listOut.message.contains("财务审计（任务 A 专属）"), "任务 B 绝不能看到任务 A 自己在后台发起的协作")
        XCTAssertTrue(listOut.message.contains("主聊协作"), "沿用主聊权限时应仍可访问主聊发起的协作")

        let interruptOut = try await h.provider.executeToolForTesting(
            runID: bgIDB,
            owner: sessionB,
            name: "interrupt_agent",
            argumentsJSON: #"{"run_id":"\#(collabFromA.uuidString)"}"#,
            callID: "bg-b-int",
            approvalPolicy: .inheritingSession(h.origin),
            isBackgroundTask: true
        )
        XCTAssertFalse(interruptOut.succeeded, "任务 B 不得中断任务 A 在后台发起的协作")
        await h.tasks.finish(bgIDB, status: .completed)
    }

    /// P2-1: Auto-detached background task inherits the verified triggering direct user text,
    /// so `todo_add(kind: "todo", user_request: ...)` stays `.todo` instead of downgrading to `.suggested`.
    func testBackgroundTodoPreservesDirectUserRequestWithoutDowngrade() async throws {
        let bridge = DesktopProviderBridge.shared
        let model = ScriptedModel { _, _, callIndex in
            switch callIndex {
            case 1:
                return try bridge.toolInvocation(callId: "td-1", name: DesktopCurrentTime.toolName, arguments: "{}")
            case 2:
                return try bridge.toolInvocation(
                    callId: "td-2",
                    name: "todo_add",
                    arguments: #"{"title":"周五前提交季度报销","kind":"todo","user_request":"周五前提交季度报销"}"#
                )
            default:
                return try XCTUnwrap(bridge.messages(json: DesktopJSON.encode([
                    DesktopMessage(role: .assistant, text: "已把待办记好了。")
                ])).first)
            }
        }
        let h = try makeHarness(model: model, autoDetachStep: 2)
        defer { h.cleanup() }

        h.workspace.draft = "先看一下现在时间，然后帮我记个待办：周五前提交季度报销"
        h.workspace.send()

        try await h.waitUntil {
            h.workspace.backgroundConsumers.isEmpty && h.tasks.records.contains(where: { $0.background != nil && $0.status == .completed })
        }
        let created = try XCTUnwrap(h.workspace.personalTodos.state.items.first(where: { $0.title == "周五前提交季度报销" }))
        XCTAssertEqual(created.kind, .todo, "后台任务继承触发原话后，明确交办的待办必须保持 kind == .todo 而非降级为 suggested")
    }

    /// P2-2 + P2-3:
    /// 1) Stage reports > 4000 chars are preserved intact without silent truncation.
    /// 2) Repeating the same callID or identical text is idempotent (same messageID, single bubble).
    /// 3) Stage updates queued while main chat is busy are cleared on stop and never delivered afterward.
    func testStageProgressKeepsFullLongTextIsIdempotentAndDroppedOnStop() async throws {
        let bridge = DesktopProviderBridge.shared
        let holdLock = NSLock()
        nonisolated(unsafe) var holdMainChat = true
        let model = ScriptedModel { users, _, _ in
            if users.contains(where: { $0.contains("占住前台聊天") }) {
                while holdLock.withLock({ holdMainChat }) {
                    try await Task.sleep(for: .milliseconds(15))
                }
                return try XCTUnwrap(bridge.messages(json: DesktopJSON.encode([
                    DesktopMessage(role: .assistant, text: "前台聊完了。")
                ])).first)
            }
            return try XCTUnwrap(bridge.messages(json: DesktopJSON.encode([DesktopMessage(role: .assistant, text: "ok")])).first)
        }
        let h = try makeHarness(model: model)
        defer {
            holdLock.withLock { holdMainChat = false }
            h.cleanup()
        }

        let bgSession = UUID()
        let bgID = try await h.tasks.begin(conversationID: bgSession, title: "长汇报与停止测试", source: .background, cancel: {})
        let originID = h.origin
        let saved = try await h.tasks.journal.change(bgID) {
            $0.background = DesktopBackgroundWork(
                origin: originID, request: "阶段汇报测试",
                deadline: Date().addingTimeInterval(600), maxRounds: 8, tools: true
            )
        }
        h.tasks.publish(saved)

        // 1) > 4000 chars preserved intact + idempotent on repeated callID and identical text.
        let longTail = "【尾部关键结论-5200字】"
        let longText = String(repeating: "阶段正文内容。", count: 700) + longTail
        XCTAssertGreaterThan(longText.count, 4500)
        let first = try await h.workspace.postBackgroundStageUpdate(bgID, text: longText, callID: "stage-call-1")
        XCTAssertTrue(first.delivered)
        let repeatSameCall = try await h.workspace.postBackgroundStageUpdate(bgID, text: longText, callID: "stage-call-1")
        let repeatSameText = try await h.workspace.postBackgroundStageUpdate(bgID, text: longText, callID: "stage-call-2")
        XCTAssertEqual(repeatSameCall.id, first.id, "相同 callID 重复汇报必须幂等复用同一 messageID")
        XCTAssertEqual(repeatSameText.id, first.id, "相同内容重复汇报必须幂等不产生重复气泡")
        let deliveredBubbles = (h.workspace.conversations.first(where: { $0.id == h.origin })?.messages ?? [])
            .filter { $0.text.contains(longTail) }
        XCTAssertEqual(deliveredBubbles.count, 1, "只应落盘一条完整气泡且不截断尾部")
        XCTAssertEqual(deliveredBubbles.first?.text, longText)

        // 2) Queue a stage notice while main chat is busy, then stop the background task.
        h.workspace.draft = "占住前台聊天"
        h.workspace.send()
        try await h.waitUntil { !h.workspace.activeTasks.isEmpty }

        let queuedText = "停止前积压的阶段消息-绝不能在停止后冒出"
        let queued = try await h.workspace.postBackgroundStageUpdate(bgID, text: queuedText, callID: "stage-queued")
        XCTAssertFalse(queued.delivered, "主会话忙碌时阶段汇报应先排队")
        XCTAssertEqual(h.tasks.records.first(where: { $0.id == bgID })?.background?.pendingStageNotices?.count, 1)

        // Stop the background task while the stage message is still queued.
        h.tasks.cancel(bgID)
        await h.tasks.finish(bgID, status: .cancelled)
        XCTAssertNil(h.tasks.records.first(where: { $0.id == bgID })?.background?.pendingStageNotices,
                     "停止后台任务时必须清空积压的未投递阶段汇报")

        // Release foreground chat and flush background delivery.
        holdLock.withLock { holdMainChat = false }
        try await h.waitUntil { h.workspace.activeTasks.isEmpty }
        await h.workspace.deliverBackgroundResult(bgID)
        await h.workspace.deliverBackgroundStageNotices(bgID)
        let allTexts = (h.workspace.conversations.first(where: { $0.id == h.origin })?.messages ?? []).map(\.text)
        XCTAssertFalse(allTexts.contains(where: { $0.contains(queuedText) }),
                       "任务停止后绝不能再投递停止前积压的阶段消息")
    }

    /// P2-4: Concurrent background `mcp_call_tool` on a server that is already `.connecting`
    /// awaits and reuses the in-flight connection instead of disconnecting/cancelling it.
    func testConcurrentMCPAutoConnectReusesInFlightConnection() async throws {
        let bridge = DesktopProviderBridge.shared
        let model = ScriptedModel { _, _, _ in
            try XCTUnwrap(bridge.messages(json: DesktopJSON.encode([DesktopMessage(role: .assistant, text: "ok")])).first)
        }
        let h = try makeHarness(model: model)
        defer { h.cleanup() }

        h.mcpTransport.lock.withLock { h.mcpTransport.connectDelayMs = 120 }
        var server = DesktopMCPServer()
        server.name = "ConcurrentMCP"
        server.url = "https://mcp-concurrent.example.com/mcp"
        try h.mcp.store.upsert(server)

        let bgSession = UUID()
        let bgID = try await h.tasks.begin(conversationID: bgSession, title: "并发 MCP 连接", source: .background, cancel: {})
        let originID = h.origin
        let saved = try await h.tasks.journal.change(bgID) {
            $0.background = DesktopBackgroundWork(
                origin: originID, request: "并发 MCP",
                deadline: Date().addingTimeInterval(600), maxRounds: 8, tools: true
            )
        }
        h.tasks.publish(saved)

        // Start a slow connect first so statusByServer[server.id] == .connecting.
        let initialConnect = Task { try await h.mcp.connect(id: server.id) }
        try await h.waitUntil { h.mcp.statusByServer[server.id] == .connecting }

        // Concurrently invoke background mcp_call_tool while initialConnect is in flight.
        let outcome = try await h.provider.executeToolForTesting(
            runID: bgID,
            owner: bgSession,
            name: "mcp_call_tool",
            argumentsJSON: #"{"server_id":"\#(server.id.uuidString)","name":"synara_read_task","arguments":{"id":"c1"}}"#,
            callID: "bg-mcp-concurrent",
            approvalPolicy: .inheritingSession(h.origin),
            isBackgroundTask: true
        )
        try await initialConnect.value
        XCTAssertTrue(outcome.succeeded, "并发连接期间的后台 MCP 调用应等待复用连接并成功: \(outcome.message)")
        XCTAssertEqual(h.mcpTransport.lock.withLock { h.mcpTransport.initCalls }, 1,
                       "并发按需连接不得打断正在进行的 initialize")
        XCTAssertEqual(h.mcpTransport.lock.withLock { h.mcpTransport.listCalls }, 1,
                       "并发按需连接不得重复打断并重跑 tools/list")
        await h.tasks.finish(bgID, status: .completed)
    }

    /// P2-5 + 8-item cap removal:
    /// 1) `checkpointBackground` preserves side-effect receipts even after >10 turns trim `checkpoint`.
    /// 2) `activeBackgroundTasksContext` lists all live background tasks without an arbitrary 8-item cap.
    func testCheckpointPreservesSideEffectReceiptsAndMainChatListsAllBackgroundTasks() async throws {
        let bridge = DesktopProviderBridge.shared
        let model = ScriptedModel { _, _, _ in
            try XCTUnwrap(bridge.messages(json: DesktopJSON.encode([DesktopMessage(role: .assistant, text: "ok")])).first)
        }
        let h = try makeHarness(model: model)
        defer { h.cleanup() }

        // 1) Side-effect receipt preservation across >12 turns.
        let bgSession = UUID()
        let bgID = try await h.tasks.begin(conversationID: bgSession, title: "检查点回执测试", source: .background, cancel: {})
        let originID = h.origin
        let saved = try await h.tasks.journal.change(bgID) {
            $0.transactions = [
                DesktopToolTransaction(id: "se-call-1", name: "todo_add", argsDigest: "abcdef1234567890", effect: "sideEffect", state: "finished", outcome: "completed")
            ]
            $0.background = DesktopBackgroundWork(
                origin: originID, request: "长任务",
                deadline: Date().addingTimeInterval(600), maxRounds: 20, tools: true
            )
        }
        h.tasks.publish(saved)
        var firstTurn = DesktopMessage(role: .assistant, text: "第1步写入完成")
        firstTurn.tools = [DesktopToolCall(id: "se-call-1", name: "todo_add", input: "{}", output: #"{"ok":true,"id":"todo-99"}"#, status: .complete)]
        let laterTurns = (2...13).map { DesktopMessage(role: .assistant, text: "后续纯文本轮次 \($0)") }
        let ok = await h.tasks.checkpointBackground(bgID, turns: [firstTurn] + laterTurns)
        XCTAssertTrue(ok)
        let receipts = h.tasks.records.first(where: { $0.id == bgID })?.background?.sideEffectReceipts ?? []
        XCTAssertTrue(receipts.contains(where: { $0.contains("[se-call-1]") && $0.contains("todo_add") && $0.contains("todo-99") }),
                      "超过 10 轮后关键副作用回执仍必须保留在 sideEffectReceipts: \(receipts)")
        await h.tasks.finish(bgID, status: .completed)

        // 2) Create 10 live background tasks for origin and confirm all 10 appear in main chat routing hint.
        var liveIDs: [UUID] = []
        for idx in 1...10 {
            let tid = try await h.tasks.begin(conversationID: UUID(), title: "并跑后台任务-\(idx)", source: .background, cancel: {})
            let rec = try await h.tasks.journal.change(tid) {
                $0.background = DesktopBackgroundWork(
                    origin: originID, request: "任务 \(idx)",
                    deadline: Date().addingTimeInterval(600), maxRounds: 8, tools: true
                )
            }
            h.tasks.publish(rec)
            liveIDs.append(tid)
        }
        let config = try XCTUnwrap(h.workspace.settings.selectedProvider)
        let built = try h.workspace.requestMessages(
            [DesktopMessage(role: .user, text: "随便聊聊")],
            conversationID: h.origin,
            configuration: config
        )
        let allPromptText = built.map { $0.text }.joined(separator: "\n")
        for tid in liveIDs {
            XCTAssertTrue(allPromptText.contains(tid.uuidString),
                          "主聊后台任务提示不应截断在第 8 项，应包含全部活跃任务 ID: \(tid.uuidString)")
        }
        for tid in liveIDs {
            await h.tasks.finish(tid, status: .completed)
        }
    }
}
#endif
