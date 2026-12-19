import XCTest
@preconcurrency import Shared
@testable import iosApp

@MainActor
final class IOSEditableToolTests: XCTestCase {
    private func runtime(wake: IOSWakeScheduler? = nil) throws -> ChatToolRuntime {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "editable.\(UUID())"))
        var secrets: [String:String] = [:]
        let store = IOSMcpConfigStore(userDefaults: defaults, loadCredential: { secrets[$0] },
            storeCredential: { secrets[$0] = $1; return true }, deleteCredential: { secrets[$0] = nil; return true })
        let shared = IOSSharedSettingsStore(userDefaults: defaults, loadCredential: { secrets[$0] },
            storeCredential: { secrets[$0] = $1; return true }, deleteCredential: { secrets[$0] = nil; return true })
        let manager = IOSMcpManager(serverProvider: { store.servers },
            discoveredToolSink: { store.mergeDiscoveredTools(named: $0, tools: $1) },
            clientFactory: { _ in EditableClient() })
        return ChatToolRuntime(settingsStore: SettingsStore(userDefaults: defaults), sharedSettings: shared,
            localToolExecutor: nil, searchTransport: IOSURLSessionSearchHTTPTransport(),
            mcpManager: manager, mcpConfigStore: store, wakeScheduler: wake)
    }

    private func pending(_ name: String, _ args: [String:Any], managed: Bool = true) -> ChatPendingToolApproval {
        let call = UIMessagePart.Tool(toolCallId: UUID().uuidString, toolName: name, input: IOSWorkspaceStore.json(args),
            output: [], approvalState: ToolApprovalState.Auto.shared, streamIndex: nil, metadata: nil)
        return ChatPendingToolApproval(toolCall: call, providerSetting: IOSChatForegroundFixtures.makeProviderSetting(),
            params: IOSChatForegroundFixtures.makeParams(toolNames: [name]), runId: "r", startedAt: 1, inputDigest: "",
            conversationId: nil, baseMessages: [IOSChatForegroundFixtures.assistantMessage(parts: [call])],
            executionPolicy: IOSExecutionPolicySnapshot(capabilityPolicies: [:], globalAutoApproveEnabled: true,
                highRiskAutoApproveEnabled: managed, execJavaScriptEnabled: false, webSearchEnabled: true))
    }

    private func execute(_ runtime: ChatToolRuntime, _ request: ChatPendingToolApproval) async -> ChatToolRuntimeResult {
        await runtime.execute(.init(kind: .advanced, toolCall: request.toolCall), context: request)
    }

    func testRedactedBatchTailSurvivesApproval() async throws {
        let rt = try runtime()
        let config = pending("app_config", ["action":"set","domain":"settings","values":["fontScale":1.2]], managed:false)
        let mcp = pending("mcp_manage", ["action":"add","name":"new","url":"https://new.example","headers":["Authorization":"fixture"]])
        let calls = [config.toolCall, mcp.toolCall]
        let held = rt.dynamicToolLifecycle.sshArguments
        held.stageBatch(runId: "r", inputs: calls.map { ($0.toolCallId, $0.input) })
        let sanitized = IOSSecretArgumentRedaction.redactingSecrets(in: IOSChatForegroundFixtures.assistantMessage(parts: calls))
        for (index, original) in [config, mcp].enumerated() {
            let call = try XCTUnwrap(sanitized.parts[index] as? UIMessagePart.Tool)
            XCTAssertTrue(IOSSecretArgumentRedaction.containsRedactedSecretArgument(call.input))
            let restored = ChatPendingToolApproval(toolCall: call, providerSetting: original.providerSetting, params: original.params,
                runId: "r", startedAt: 1, inputDigest: "", conversationId: nil, baseMessages: [sanitized],
                executionPolicy: original.executionPolicy)
            let outcome = await execute(rt, restored)
            if index == 0 {
                guard case .waitingForApproval = outcome else { return XCTFail("Expected settings card") }
                _ = await rt.finishMcpApproval(pending: restored, allow: true)
            }
        }
        XCTAssertEqual(rt.sharedSettings.defaults.double(forKey: IOSDisplayPreferenceKeys.fontScale), 1.2)
        XCTAssertEqual(rt.mcpConfigStore.servers.first?.headers["Authorization"], "fixture")
        XCTAssertEqual(held.count, 0)
    }

    func testWakeDatesAndRequestIdentity() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let scheduler = IOSWakeScheduler(store: IOSWakeTaskStore(fileURL: file))
        let rt = try runtime(wake: scheduler)
        let source = pending("app_config", [:])
        let conversation = KotlinUuid.companion.random()
        for (run, time) in [("bad","never"),("a","2030-01-01T00:00:00.123Z"),("b","2030-01-01T00:00:00Z")] {
            let request = ChatPendingToolApproval(toolCall: source.toolCall, providerSetting: source.providerSetting,
                params: source.params, runId: run, startedAt: 1, inputDigest: "", conversationId: conversation,
                baseMessages: [IOSChatForegroundFixtures.userMessage("提醒我")])
            let input = IOSWorkspaceStore.json(["domain":"rules_automation","action":"upsert",
                "values":["prompt":"提醒我","event":"event","fire_at":time]])
            let output = await rt.executeEditable(request, input: input)
            XCTAssertEqual(ChatToolCallParsing.jsonObject(output)?["ok"] as? Bool, run != "bad", output)
        }
        XCTAssertEqual(Set(scheduler.store.tasks.map(\.requestID)), Set(["a:", "b:"].map { $0 + source.toolCall.toolCallId }))
        let task = try XCTUnwrap(scheduler.store.tasks.first { $0.sourceRunID == "a" })
        XCTAssertEqual(try XCTUnwrap(task.fireAt).timeIntervalSince1970, 1893456000.123, accuracy: 0.001)
    }

    private struct BackgroundExecutor: @unchecked Sendable {
        let base: any IOSToolExecutor
        func run(_ tool: UIMessagePart.Tool) async -> IOSAgentToolOutcome {
            await base.execute(tool: tool, isUserInitiated: false)
        }
    }

    func testBackgroundEditableCatalogAndPolicy() async throws {
        let rt = try runtime()
        let bridge = IOSChatBackgroundGenerationCoordinator.makeBackgroundToolExposureBridge(
            fullToolNames: Array(IOSEditableTool.names), handoffVisibleTools: IOSEditableTool.declarations)
        XCTAssertTrue(IOSEditableTool.names.isSubset(of: Set(bridge.fullToolDeclarations().map(\.name))))
        let params = IOSChatForegroundFixtures.makeParams(toolNames: [], tools: bridge.visibleTools())
        for managed in [false, true] {
            let policy = pending("app_config", [:], managed: managed)
            let executors = rt.backgroundToolExecutors(providerSetting: policy.providerSetting, params: params,
                runId: "r", executionPolicy: policy.executionPolicy)
            let read = pending("mcp_manage", ["action":"list"])
            let write = pending("app_config", ["action":"set","domain":"settings","values":["fontScale":1.2]])
            let draft = pending("composer_draft", ["action":"get"])
            for request in [read, write, draft] {
                let tool = request.toolCall
                let executor = try XCTUnwrap(executors[tool.toolName])
                let result = await BackgroundExecutor(base: executor).run(tool)
                if tool.toolName == "composer_draft" || (tool.toolName == "app_config" && !managed) {
                    guard case .denied(let reason) = result else { return XCTFail("Expected foreground") }
                    XCTAssertTrue(reason.contains("前台"))
                } else {
                    guard case .filled(let text) = result else { return XCTFail("Missing result") }
                    XCTAssertEqual(ChatToolCallParsing.jsonObject(text)?["ok"] as? Bool, true)
                }
            }
        }
    }

    func testMcpUpdateRefreshesToolsAndPreservesAuthentication() async throws {
        let rt = try runtime()
        try rt.mcpConfigStore.upsert(.sse(name: "site", url: "https://old.example", headers: ["Authorization":"fixture"]))
        await rt.mcpManager.syncAll()
        let bridge = IosToolExposureBridge(tools: IOSEditableTool.declarations)
        XCTAssertEqual(Set(IOSEditableTool.declarations.map(\.name)), IOSEditableTool.names)
        let args = ["action":"update", "name":"site", "url":"https://new.example"]
        let request = pending("mcp_manage", args, managed: false)
        guard case .waitingForApproval(.mcp) = await execute(rt, request) else { return XCTFail("missing card") }
        XCTAssertEqual(rt.mcpConfigStore.servers.first?.url, "https://old.example")
        _ = await rt.finishMcpApproval(pending: request, allow: true)
        let server = try XCTUnwrap(rt.mcpConfigStore.servers.first)
        XCTAssertEqual(server.url, "https://new.example")
        XCTAssertEqual(server.headers, ["Authorization":"fixture"])
        XCTAssertEqual(server.transportKey, "sse")
        XCTAssertTrue(server.enabled)
        XCTAssertEqual(rt.changedMcpServers, ["site"])
        rt.refreshEditableMcpCatalog(bridge, recipes: nil)
        XCTAssertTrue(bridge.visibleTools().contains { $0.name.hasSuffix("new_tool") }, "\(bridge.visibleTools().map(\.name))")
        XCTAssertFalse(bridge.fullToolDeclarations().contains { $0.name.hasSuffix("old_tool") })
        let output = try await rt.mcpManager.callTool(serverName: "site", toolName: "new_tool", arguments: [:])
        XCTAssertEqual(output, "https://new.example")
        let get = pending("mcp_manage", ["action":"get","name":"site"])
        let masked = await rt.executeEditable(get, input: get.toolCall.input)
        XCTAssertFalse(masked.contains("fixture"))
    }

    func testDiscoveryAndInputRedaction() throws {
        let rt = try runtime()
        let vm = ChatViewModel(settingsStore: rt.settingsStore, sharedSettings: rt.sharedSettings, autoGenerateResponses: false)
        vm.currentRun.state.messages = [IOSChatForegroundFixtures.userMessage("修改 MCP URL、语音设置，填写输入框")]
        let params = vm.makeTextGenerationParams()
        XCTAssertTrue(IOSEditableTool.names.isSubset(of: Set(params.tools.map(\.name))))
        let names = ChatViewModel.firstRoundPassthroughToolNames(
            for: [IOSChatForegroundFixtures.userMessage("改 MCP URL、语音设置，填写输入框")],
            availableToolNames: IOSEditableTool.names)
        XCTAssertEqual(Set(names), IOSEditableTool.names)
        for name in names { XCTAssertNotNil(IOSCapabilityRegistry.capability(forToolName: name)) }
        let input = #"{"values":{"api_key":"test-secret"},"headers":{"Authorization":"test-secret"},"url":"https://test.example/?key=test-secret"}"#
        XCTAssertFalse(IOSSecretArgumentRedaction.redactedArgumentsJSON(input).contains("test-secret"))
    }

    func testManagedPermissionsAndDailyApproval() async throws {
        let rt = try runtime()
        let args: [String:Any] = ["action":"set","domain":"permissions","values":["mode":"fullAutonomy","autoApprovalGate":"off"]]
        let request = pending("app_config", args, managed: false)
        guard case .waitingForApproval(.mcp) = await execute(rt, request) else { return XCTFail("missing card") }
        let key = "app.amber.ios.highRiskAutoApprove"
        XCTAssertFalse(rt.sharedSettings.defaults.bool(forKey: key))
        guard case .completed = await execute(rt, pending("app_config", args)) else { return XCTFail("managed paused") }
        XCTAssertTrue(rt.sharedSettings.defaults.bool(forKey: key))
        let read = pending("app_config", ["action":"get","domain":"permissions"], managed: false)
        guard case .completed = await execute(rt, read) else { return XCTFail("read paused") }
        let draft = pending("composer_draft", ["action":"set","text":"hello","submit":true], managed: false)
        guard case .waitingForApproval(.mcp) = await execute(rt, draft) else { return XCTFail("submit without card") }
    }

    func testProviderKeyRoundTripAndDelete() async throws {
        let rt = try runtime()
        let secret = "unit-only-4567890-1234567"
        let create = pending("app_config", ["domain":"providers","action":"upsert",
            "values":["name":"Fixture","base_url":"https://model.example/v1","api_key":secret]])
        guard case .completed = await execute(rt, create) else { return XCTFail("managed paused") }
        let id = try XCTUnwrap(rt.sharedSettings.snapshot.providers.first(where: { $0.name == "Fixture" })?.id.description())
        var args: [String:Any] = ["domain":"providers","action":"get","id":id]
        let masked = await rt.executeEditable(create, input: IOSWorkspaceStore.json(args))
        XCTAssertFalse(masked.contains(secret))
        args["include_secrets"] = true
        guard case .waitingForApproval(.mcp) = await execute(rt, pending("app_config", args, managed: false)) else { return XCTFail("missing key approval") }
        guard case .completed = await execute(rt, pending("app_config", args)) else { return XCTFail("managed paused") }
        let raw = await rt.executeEditable(create, input: IOSWorkspaceStore.json(args))
        XCTAssertTrue(raw.contains(secret))
        _ = await execute(rt, pending("app_config", ["action":"set","domain":"providers","id":id,"values":["name":"Updated"]]))
        XCTAssertTrue(rt.sharedSettings.snapshot.providers.contains { $0.name == "Updated" })
        _ = await execute(rt, pending("app_config", ["action":"delete","domain":"providers","id":id]))
        XCTAssertFalse(rt.sharedSettings.snapshot.providers.contains { $0.id.description() == id })
    }

    func testSSHProfileOnlyReturnsSecretForExplicitRead() async throws {
        let rt = try runtime()
        let args: [String:Any] = ["domain":"ssh_hosts","action":"upsert",
            "values":["name":"fixture","username":"tester","host":"test.invalid","password":"fixture-secret"]]
        let create = pending("app_config", args)
        _ = await execute(rt, create)
        let id = try XCTUnwrap(rt.settingsStore.sshProfiles.first?.id)
        defer { try? rt.settingsStore.deleteSSHProfile(id: id) }
        var read = pending("app_config", ["domain":"ssh_hosts","action":"get","id":id])
        let masked = await rt.executeEditable(read, input: read.toolCall.input)
        XCTAssertFalse(masked.contains("fixture-secret"))
        read = pending("app_config", ["domain":"ssh_hosts","action":"get","id":id,"include_secrets":true])
        let raw = await rt.executeEditable(read, input: read.toolCall.input)
        XCTAssertTrue(raw.contains("fixture-secret"))
        _ = await execute(rt, pending("app_config", ["domain":"ssh_hosts","action":"delete","id":id]))
        XCTAssertTrue(rt.settingsStore.sshProfiles.isEmpty)
    }

    func testSettingsAndVoiceUseLivePreferences() async throws {
        let rt = try runtime()
        _ = await execute(rt, pending("app_config", ["action":"set","domain":"settings","values":["replyDeliveryMode":"segmented","fontScale":1.1]]))
        XCTAssertEqual(rt.sharedSettings.defaults.string(forKey: IOSDisplayPreferenceKeys.replyDeliveryMode), "segmented")
        XCTAssertEqual(rt.sharedSettings.defaults.double(forKey: IOSDisplayPreferenceKeys.fontScale), 1.1)
        _ = await execute(rt, pending("app_config", ["action":"set","domain":"voice_tts","values":["systemSpeechSpeed":1.2]]))
        XCTAssertEqual(rt.sharedSettings.voiceSettings.systemSpeechSpeed, 1.2)
    }

    func testDraftWaitsForOwningRunAndDoesNotSubmitEditedText() async throws {
        let rt = try runtime()
        let vm = ChatViewModel(settingsStore: rt.settingsStore, sharedSettings: rt.sharedSettings, autoGenerateResponses: false)
        rt.editComposer = { try vm.editAgentDraft($0, runID: $1) }
        let state = vm.currentRun.state
        _ = await execute(rt, pending("composer_draft", ["action":"set","text":"one","focus":true], managed:false))
        XCTAssertEqual(state.agentFocusRequest, true)
        _ = try vm.editAgentDraft(["action":"append","text":" two"], runID:"r")
        XCTAssertEqual(try vm.editAgentDraft(["action":"get"], runID:"r")["text"] as? String, "one two")
        _ = try vm.editAgentDraft(["action":"clear"], runID:"r")
        XCTAssertEqual(vm.inputText, "")
        _ = try vm.editAgentDraft(["action":"set","text":"old","submit":true], runID:"r")
        vm.settleAgentDraft(state, runID: "r", completed: false)
        XCTAssertNil(state.queuedDraft)
        XCTAssertEqual(vm.inputText, "old")
        _ = try vm.editAgentDraft(["action":"get","submit":true], runID:"r")
        vm.inputText = "edited"
        XCTAssertNil(state.queuedDraft)
        _ = await execute(rt, pending("composer_draft", ["action":"set","text":"send later","submit":true]))
        vm.settleAgentDraft(state, runID: "other", completed: true)
        XCTAssertNotNil(state.queuedDraft)
        XCTAssertFalse(vm.messages.contains { $0.toText() == "send later" })
        vm.settleAgentDraft(state, runID: "r", completed: true)
        await Task.yield()
        XCTAssertTrue(vm.messages.contains { $0.role == .user && $0.toText() == "send later" })
        XCTAssertTrue(vm.inputText.isEmpty)
    }
}

private final class EditableClient: IOSMcpClienting {
    var endpoint = ""
    func connect(config: IOSMcpServerConfig) async throws -> Bool {
        endpoint = config.url
        return config.headers["Authorization"] == "fixture"
    }
    func listTools() async throws -> [IOSMcpTool] {
        [IOSMcpTool(name: endpoint.contains("new") ? "new_tool" : "old_tool", description: nil)]
    }
    func callTool(name: String, arguments: [String:Any]) async throws -> String { endpoint }
    func disconnect() {}
}
