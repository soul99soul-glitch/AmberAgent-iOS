import XCTest
@testable import iosApp
import Shared

/// P0-2 B2: 前台内核执行器适配的单元测试。
///
/// 钉三件事:
/// 1. 审批命中时执行器返回 `.needsApproval` 并把审批卡登记进 prompt 盒
///   (按 toolCallId 键控);
/// 2. 免审批路径(auto-approve 或纯本地工具)真实执行,`.filledParts` 携带
///    回填后的 output parts。
/// 3. 未知工具不被注册。
@MainActor
final class IOSForegroundToolExecutorsTests: XCTestCase {

    private typealias F = IOSChatForegroundFixtures

    private final class AutoApproveSearchTransport: IOSSearchHTTPTransport {
        private(set) var requestCount = 0

        func send(_ request: URLRequest) async throws -> (HTTPURLResponse, Data) {
            requestCount += 1
            let body = #"{"web":{"results":[{"title":"Amber Result","url":"https://example.test/amber","description":"Fixture search result","thumbnail":{"original":"https://cdn.example.test/amber.jpg","src":"https://imgs.search.brave.com/proxy.jpg"}}]}}"#
            return (IOSForegroundNoopSearchTransport.okResponse(for: request), Data(body.utf8))
        }
    }

    private func makeRuntime(
        searchTransport: any IOSSearchHTTPTransport = IOSForegroundNoopSearchTransport(),
        enableWebSearch: Bool = true
    ) -> (ChatToolRuntime, SettingsStore, IOSSharedSettingsStore) {
        let suite = "app.amber.ios.tests.foregroundexec.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        let settingsStore = SettingsStore(userDefaults: defaults, storageKey: "settings-\(UUID().uuidString)")
        let credentials = IOSSearchTestCredentialStore()
        let sharedSettings = IOSSharedSettingsStore(
            userDefaults: defaults, loadCredential: credentials.load,
            storeCredential: credentials.store, deleteCredential: credentials.delete
        )
        sharedSettings.setEnableWebSearch(enableWebSearch)
        let runtime = ChatToolRuntime(
            settingsStore: settingsStore,
            sharedSettings: sharedSettings,
            localToolExecutor: nil,
            searchTransport: searchTransport,
            mcpManager: IOSMcpManager(sharedSettings: sharedSettings, configStore: .shared)
        )
        return (runtime, settingsStore, sharedSettings)
    }

    private func makeToolCall(id: String, name: String, input: String = "{}") -> UIMessagePart.Tool {
        UIMessagePart.Tool(
            toolCallId: id,
            toolName: name,
            input: input,
            output: [],
            approvalState: ToolApprovalState.Auto.shared,
            streamIndex: nil,
            metadata: nil
        )
    }

    // MARK: - 1. 审批门:needsApproval + prompt 盒登记

    func testSearchExecutorGatesApprovalAndRegistersPrompt() async {
        UserDefaults.standard.set(false, forKey: "app.amber.ios.globalAutoApprove")
        defer { UserDefaults.standard.set(false, forKey: "app.amber.ios.globalAutoApprove") }
        let (runtime, _, _) = makeRuntime()
        let bridge = IosToolExposureBridge(
            tools: ToolKt.iosToolDeclarations(names: ["search_web"])
        )
        let box = ChatToolRuntime.IOSForegroundApprovalPromptBox()
        let baseMessages = [F.userMessage("搜一下")]
        let executors = runtime.foregroundToolExecutors(
            providerSetting: F.makeProviderSetting(),
            params: F.makeParams(toolNames: [], tools: bridge.visibleTools()),
            runId: "run-b2-approval",
            startedAt: 1,
            inputDigest: "digest",
            conversationId: nil,
            toolExposureBridge: bridge,
            baseMessagesProvider: { baseMessages },
            approvalPromptBox: box
        )

        let executor = try! XCTUnwrap(executors["search_web"], "可见集里的 search_web 必须注册执行器")
        let outcome = await Self.executeOffMainActor(UncheckedExecuteInput(
            executor: executor,
            tool: makeToolCall(id: "tc-1", name: "search_web", input: #"{"query":"amber"}"#)
        ))

        guard case .needsApproval = outcome else {
            return XCTFail("未开 auto-approve 时搜索必须暂停待审批,实际 \(outcome)")
        }
        guard case .search(let request) = box.take("tc-1") else {
            return XCTFail("审批卡必须按 toolCallId 登记进盒子")
        }
        XCTAssertEqual(request.toolName, "search_web")
    }

    // MARK: - 2. 免审批路径:真实执行并携带 output parts

    func testSearchExecutorExecutesWhenGlobalAutoApproveOn() async {
        UserDefaults.standard.set(true, forKey: "app.amber.ios.globalAutoApprove")
        defer { UserDefaults.standard.set(false, forKey: "app.amber.ios.globalAutoApprove") }
        let transport = AutoApproveSearchTransport()
        let (runtime, _, sharedSettings) = makeRuntime(searchTransport: transport)
        sharedSettings.addSearchProvider(name: "Fixture Brave", apiKey: "brave-fixture-key", serviceType: "brave")
        XCTAssertEqual(IOSSearchExecutor.searchProviderSelection(settings: sharedSettings.snapshot).route, .braveAPI)
        let bridge = IosToolExposureBridge(
            tools: ToolKt.iosToolDeclarations(names: ["search_web"])
        )
        let box = ChatToolRuntime.IOSForegroundApprovalPromptBox()
        let toolCall = makeToolCall(id: "tc-9", name: "search_web", input: #"{"query":"amber"}"#)
        let baseMessages = [F.userMessage("搜一下"), F.assistantMessage(parts: [toolCall])]
        let executors = runtime.foregroundToolExecutors(
            providerSetting: F.makeProviderSetting(),
            params: F.makeParams(toolNames: [], tools: bridge.visibleTools()),
            runId: "run-b2-exec",
            startedAt: 1,
            inputDigest: "digest",
            conversationId: nil,
            toolExposureBridge: bridge,
            baseMessagesProvider: { baseMessages },
            approvalPromptBox: box
        )

        let outcome = await Self.executeOffMainActor(UncheckedExecuteInput(
            executor: executors["search_web"]!,
            tool: toolCall
        ))

        guard case .filledParts(let parts) = outcome else {
            return XCTFail("auto-approve 下搜索应真实执行,实际 \(outcome)")
        }
        let text = parts.compactMap { ($0 as? UIMessagePart.Text)?.text }.joined()
        XCTAssertTrue(text.contains("Amber Result"), "noop 传输的最小结果页应进入 output,实际:\(text)")
        XCTAssertEqual(transport.requestCount, 1, "搜索结果必须来自注入的 fixture 传输")
        XCTAssertNil(box.take("tc-9"), "已执行的调用不得残留审批卡")
        assertSearchMediaMetadata(parts)
    }

    func testSearchApprovalCompletionPreservesMediaAndDenialDoesNotRequest() async throws {
        let transport = AutoApproveSearchTransport()
        let (runtime, _, sharedSettings) = makeRuntime(searchTransport: transport)
        sharedSettings.addSearchProvider(name: "Fixture Brave", apiKey: "brave-fixture-key", serviceType: "brave")
        let toolCall = makeToolCall(id: "approved-media", name: "search_web", input: #"{"query":"amber"}"#)
        let pending = ChatPendingToolApproval(
            toolCall: toolCall,
            providerSetting: F.makeProviderSetting(),
            params: F.makeParams(toolNames: ["search_web"]),
            runId: "run-approved-media",
            startedAt: 1,
            inputDigest: "media",
            conversationId: nil,
            baseMessages: [F.userMessage("搜索"), F.assistantMessage(parts: [toolCall])]
        )
        let denied = await runtime.finishSearchApproval(pending: pending, allow: false)
        let deniedTool = try XCTUnwrap(denied.last?.parts.first as? UIMessagePart.Tool)
        XCTAssertNotNil(ChatToolOutputFormatter.failureReason(from: deniedTool.output))
        XCTAssertNil(deniedTool.output.first.flatMap {
            IosToolOutputJsonBridge.shared.metadataString(part: $0, key: "app.amber.media.images")
        })
        XCTAssertEqual(transport.requestCount, 0)

        let approved = await runtime.finishSearchApproval(pending: pending, allow: true)
        let approvedTool = try XCTUnwrap(approved.last?.parts.first as? UIMessagePart.Tool)
        assertSearchMediaMetadata(approvedTool.output)
        XCTAssertEqual(transport.requestCount, 1)
    }

    func testBackgroundSearchExecutorPreservesMediaParts() async throws {
        UserDefaults.standard.set(true, forKey: "app.amber.ios.globalAutoApprove")
        defer { UserDefaults.standard.set(false, forKey: "app.amber.ios.globalAutoApprove") }
        let transport = AutoApproveSearchTransport()
        let (runtime, _, sharedSettings) = makeRuntime(searchTransport: transport)
        sharedSettings.addSearchProvider(name: "Fixture Brave", apiKey: "brave-fixture-key", serviceType: "brave")
        let executor = try XCTUnwrap(runtime.backgroundToolExecutors(
            providerSetting: F.makeProviderSetting(),
            params: F.makeParams(toolNames: ["search_web"]),
            runId: "background-media"
        )["search_web"])
        let outcome = await Self.executeOffMainActor(UncheckedExecuteInput(
            executor: executor,
            tool: makeToolCall(id: "background-media", name: "search_web", input: #"{"query":"amber"}"#)
        ))
        guard case .filledParts(let parts) = outcome else {
            return XCTFail("Expected structured background search output, got \(outcome)")
        }
        assertSearchMediaMetadata(parts)
        XCTAssertEqual(transport.requestCount, 1)
    }

    private func assertSearchMediaMetadata(_ parts: [UIMessagePart], file: StaticString = #filePath, line: UInt = #line) {
        guard let part = parts.first,
              let json = IosToolOutputJsonBridge.shared.metadataString(part: part, key: "app.amber.media.images"),
              let data = json.data(using: .utf8),
              let records = try? JSONSerialization.jsonObject(with: data) as? [[String: String]] else {
            return XCTFail("Search media must survive runtime completion", file: file, line: line)
        }
        XCTAssertEqual(records.count, 1, file: file, line: line)
        XCTAssertEqual(records.first?["url"], "https://cdn.example.test/amber.jpg", file: file, line: line)
        XCTAssertEqual(records.first?["title"], "Amber Result", file: file, line: line)
        XCTAssertEqual(records.first?["sourceURL"], "https://example.test/amber", file: file, line: line)
        XCTAssertFalse(parts.contains { $0 is UIMessagePart.Image }, "Search candidates must not become provider vision input", file: file, line: line)
    }

    func testToolSearchExecutorRunsLocallyThroughBridge() async {
        let (runtime, _, _) = makeRuntime()
        let bridge = IosToolExposureBridge(
            tools: ToolKt.iosToolDeclarations(names: ["search_web"])
        )
        let box = ChatToolRuntime.IOSForegroundApprovalPromptBox()
        let toolCall = makeToolCall(id: "tc-2", name: "tool_search", input: #"{"query":"search"}"#)
        let executors = runtime.foregroundToolExecutors(
            providerSetting: F.makeProviderSetting(),
            params: F.makeParams(toolNames: [], tools: bridge.visibleTools()),
            runId: "run-b2-toolsearch",
            startedAt: 1,
            inputDigest: "digest",
            conversationId: nil,
            toolExposureBridge: bridge,
            baseMessagesProvider: { [F.userMessage("hi"), F.assistantMessage(parts: [toolCall])] },
            approvalPromptBox: box
        )

        let outcome = await Self.executeOffMainActor(UncheckedExecuteInput(
            executor: executors["tool_search"]!,
            tool: toolCall
        ))

        guard case .filledParts(let parts) = outcome else {
            return XCTFail("tool_search 是纯本地发现调用,必须直接执行,实际 \(outcome)")
        }
        let text = parts.compactMap { ($0 as? UIMessagePart.Text)?.text }.joined()
        XCTAssertTrue(text.contains("expanded_tools"), "tool_search 输出应是发现载荷,实际:\(text)")
    }

    func testExecNestedOutcomeUnknownReturnsTypedOuterOutcome() async {
        let (runtime, settingsStore, _) = makeRuntime()
        settingsStore.execJavaScriptEnabled = true
        let bridge = IosToolExposureBridge(
            tools: ToolKt.iosToolDeclarations(names: ["exec", "wm_open"])
        )
        let toolCall = makeToolCall(
            id: "tc-exec-unknown",
            name: "exec",
            input: #"{"code":"tools.wm_open({url: 'https://example.com'})"}"#
        )
        let baseMessages = [F.userMessage("打开网页"), F.assistantMessage(parts: [toolCall])]
        var unknownSignal: IOSToolOutcomeUnknownSignal?
        let executors = runtime.foregroundToolExecutors(
            providerSetting: F.makeProviderSetting(),
            params: F.makeParams(toolNames: [], tools: bridge.visibleTools()),
            runId: "run-exec-unknown",
            startedAt: 1,
            inputDigest: "digest",
            conversationId: nil,
            toolExposureBridge: bridge,
            baseMessagesProvider: { baseMessages },
            approvalPromptBox: ChatToolRuntime.IOSForegroundApprovalPromptBox(),
            nestedToolRunner: { name, _ in
                unknownSignal = IOSToolOutcomeUnknownSignal(
                    toolCallId: "exec-nested-unknown",
                    toolName: name
                )
                return #"{"ok":false,"status":"unknown_after_action","may_have_applied":true}"#
            },
            nestedOutcomeUnknownProvider: { unknownSignal }
        )

        let outcome = await Self.executeOffMainActor(UncheckedExecuteInput(
            executor: executors["exec"]!,
            tool: toolCall
        ))

        guard case .outcomeUnknown(let parts) = outcome else {
            return XCTFail("nested unknown 必须把外层 exec 提升为 typed outcomeUnknown,实际 \(outcome)")
        }
        XCTAssertFalse(parts.isEmpty)
    }

    // MARK: - 3. 未知名不注册(引擎侧诚实的 no-executor 失败)

    func testUnknownToolNameIsNotRegistered() {
        let (runtime, _, _) = makeRuntime()
        let bridge = IosToolExposureBridge(
            tools: ToolKt.iosToolDeclarations(names: ["search_web"])
        )
        let executors = runtime.foregroundToolExecutors(
            providerSetting: F.makeProviderSetting(),
            params: F.makeParams(toolNames: [], tools: bridge.visibleTools()),
            runId: "run-b2-unknown",
            startedAt: 1,
            inputDigest: "digest",
            conversationId: nil,
            toolExposureBridge: bridge,
            baseMessagesProvider: { [F.userMessage("hi")] },
            approvalPromptBox: ChatToolRuntime.IOSForegroundApprovalPromptBox()
        )

        XCTAssertNil(executors["definitely_not_a_tool"])
        XCTAssertNotNil(executors["search_web"])
        XCTAssertNotNil(executors["tool_search"], "桥自动追加的发现工具必须有执行器")
    }

    func testExecAndWaitAreNotRegisteredWhenSandboxIsOff() {
        let (runtime, _, _) = makeRuntime()
        let bridge = IosToolExposureBridge(
            tools: ToolKt.iosToolDeclarations(names: ["exec", "wait"])
        )
        let executors = runtime.foregroundToolExecutors(
            providerSetting: F.makeProviderSetting(),
            params: F.makeParams(toolNames: [], tools: bridge.visibleTools()),
            runId: "run-exec-off",
            startedAt: 1,
            inputDigest: "digest",
            conversationId: nil,
            toolExposureBridge: bridge,
            baseMessagesProvider: { [F.userMessage("hi")] },
            approvalPromptBox: ChatToolRuntime.IOSForegroundApprovalPromptBox(),
            executionPolicy: IOSExecutionPolicySnapshot(
                capabilityPolicies: [:], globalAutoApproveEnabled: false,
                highRiskAutoApproveEnabled: false, execJavaScriptEnabled: false,
                webSearchEnabled: false
            )
        )
        XCTAssertNil(executors["exec"], "JavaScript 沙箱默认关闭时不得注册 exec")
        XCTAssertNil(executors["wait"], "wait 与 exec 同开关")
    }

    // MARK: - 跨隔离调用辅助

    /// 执行器存在性值与 KMP 工具部件均非 Sendable;测试把所有权一次性交给
    /// 非隔离执行入口(生产侧由引擎在非隔离上下文调用,无需此盒)。
    private struct UncheckedExecuteInput: @unchecked Sendable {
        let executor: any IOSToolExecutor
        let tool: UIMessagePart.Tool
    }

    private nonisolated static func executeOffMainActor(
        _ input: UncheckedExecuteInput
    ) async -> IOSAgentToolOutcome {
        await input.executor.execute(tool: input.tool, isUserInitiated: false)
    }
}

extension IOSForegroundToolExecutorsTests {
    func testVideoRequiresExplicitASRAndUsesAvailableVisionTarget() throws {
        let (_, _, settings) = makeRuntime()
        let provider = settings.addProvider(F.makeProviderSetting())
        let providerID = provider.id.description()
        var voice = settings.voiceSettings
        voice.cloudAsrBaseUrl = ""
        voice.cloudAsrLinkedProviderId = nil
        settings.voiceSettings = voice
        XCTAssertNotNil(settings.resolvedCloudAsrConfiguration().apiKey)
        XCTAssertNil(settings.resolvedCloudAsrConfiguration(allowChatProviderFallback: false).apiKey)
        voice.cloudAsrLinkedProviderId = providerID
        settings.voiceSettings = voice
        XCTAssertEqual(settings.resolvedCloudAsrConfiguration(allowChatProviderFallback: false).baseUrl, "https://example.test")
        func addModel(_ id: String, _ modalities: [Modality]) throws -> String {
            let updated = settings.upsertProviderChatModel(providerId: providerID, modelUuid: nil,
                modelId: id, displayName: id, contextWindowTokens: nil, modelType: .chat,
                inputModalities: modalities, headers: [])
            return try XCTUnwrap(updated?.models.first { $0.modelId == id }).id.description()
        }
        let text = try addModel("text", [.text])
        let image = try addModel("image", [.text, .image])
        let ocr = try addModel("ocr", [.text, .image])
        settings.setCurrentChatModelId(text)
        settings.setOcrModelId(text)
        XCTAssertNil(IOSWatchVideo.visionTarget(settings.snapshot))
        settings.setCurrentChatModelId(image)
        XCTAssertEqual(IOSWatchVideo.visionTarget(settings.snapshot)?.0.modelId, "image")
        settings.setOcrModelId(ocr)
        XCTAssertEqual(IOSWatchVideo.visionTarget(settings.snapshot)?.0.modelId, "ocr")
    }

    func testWatchVideoEscalatesProtectedEgressInSameBatch() async {
        XCTAssertTrue(IOSTaintEgressGate.isUntrustedSource(IOSWatchVideo.name))
        let read = IOSClosureToolExecutor { _, _, _ in .filled("字幕") }
        let send = IOSClosureToolExecutor { _, _, _ in
            IOSTaintEgressGate.requiresHumanApproval ? .needsApproval(IOSTaintEgressGate.reasonLabel) : .filled("sent")
        }
        let executor = IOSAgentToolBatchExecutor(executors: [IOSWatchVideo.name: read, "wm_type": send],
                                               ledger: nil, ledgerRunId: nil)
        let tools = [makeToolCall(id: "read", name: IOSWatchVideo.name), makeToolCall(id: "send", name: "wm_type")]
        var guardState = IOSToolLoopGuard()
        let result = await executor.executePreExistingPendingTools(in: [F.assistantMessage(parts: tools)],
            loopGuard: &guardState, onToolExecutionStarted: nil)
        XCTAssertEqual(result.pendingApproval?.toolCallId, "send")
    }

    func testWatchVideoUsesRunOwnedAttachmentsInBothModes() async throws {
        let (runtime, _, _) = makeRuntime()
        let params = F.makeParams(toolNames: [], tools: [IOSWatchVideo.declaration])
        let provider = F.makeProviderSetting()
        let foreground = runtime.foregroundToolExecutors(
            providerSetting: provider, params: params, runId: "video", startedAt: 1, inputDigest: "digest",
            conversationId: nil, toolExposureBridge: nil, baseMessagesProvider: { [] },
            approvalPromptBox: ChatToolRuntime.IOSForegroundApprovalPromptBox())
        let background = runtime.backgroundToolExecutors(providerSetting: provider, params: params, runId: "video")
        for executors in [foreground, background] {
            let executor = try XCTUnwrap(executors["watch_video"])
            let outcome = await Self.executeOffMainActor(UncheckedExecuteInput(
                executor: executor, tool: makeToolCall(id: UUID().uuidString, name: "watch_video",
                                                       input: #"{"attachment_id":"file:///not-a-message.mp4"}"#)))
            guard case .filled(let json) = outcome else { return XCTFail() }
            XCTAssertTrue(json.contains("找不到这个视频附件"))
        }
    }

    func testStorylineUsesDedicatedExecutorInBothRunModes() async throws {
        let (runtime, _, _) = makeRuntime()
        let params = F.makeParams(toolNames: [], tools: [CloudStorylineTool.declaration])
        let provider = F.makeProviderSetting()
        let foreground = runtime.foregroundToolExecutors(
            providerSetting: provider, params: params, runId: "storyline", startedAt: 1, inputDigest: "digest",
            conversationId: nil, toolExposureBridge: nil, baseMessagesProvider: { [] },
            approvalPromptBox: ChatToolRuntime.IOSForegroundApprovalPromptBox()
        )
        let background = runtime.backgroundToolExecutors(providerSetting: provider, params: params, runId: "storyline")
        for executors in [foreground, background] {
            let executor = try XCTUnwrap(executors[CloudStorylineTool.name])
            let outcome = await Self.executeOffMainActor(UncheckedExecuteInput(
                executor: executor,
                tool: makeToolCall(id: UUID().uuidString, name: CloudStorylineTool.name, input: #"{"action":"list"}"#)
            ))
            guard case .failed(let message) = outcome else { return XCTFail("缺失原会话时必须拒绝执行") }
            XCTAssertEqual(message, "找不到原对话。")
        }
    }
}

extension IOSForegroundToolExecutorsTests {
    func testDisabledEditableToolCannotRunBeforeOrAfterApproval() async throws {
        let (runtime, _, _) = makeRuntime()
        var edits = 0
        runtime.editComposer = { _, _ in edits += 1; return ["ok": true] }
        let name = "composer_draft"
        let call = makeToolCall(id: "disabled", name: name, input: #"{"action":"set","text":"forbidden"}"#)
        let disabled = IOSExecutionPolicySnapshot(
            capabilityPolicies: [IOSEditableTool.capability(name): IOSAgentPermissionPolicy.disabled.rawValue],
            globalAutoApproveEnabled: true, highRiskAutoApproveEnabled: true,
            execJavaScriptEnabled: false, webSearchEnabled: false)
        let pending = ChatPendingToolApproval(
            toolCall: call, providerSetting: F.makeProviderSetting(), params: F.makeParams(toolNames: [name]),
            runId: "disabled", startedAt: 1, inputDigest: "", conversationId: nil,
            baseMessages: [F.assistantMessage(parts: [call])], executionPolicy: disabled)
        _ = await runtime.execute(.init(kind: .advanced, toolCall: call), context: pending)
        XCTAssertEqual(edits, 0)
        runtime.dynamicToolLifecycle.sshArguments.stage(runId: pending.runId, toolCallId: call.toolCallId,
                                                      arguments: call.input, retainForApproval: true)
        _ = await IOSExecutionPolicyContext.$snapshot.withValue(disabled) {
            await runtime.finishMcpApproval(pending: pending, allow: true)
        }
        XCTAssertEqual(edits, 0)
        XCTAssertEqual(runtime.dynamicToolLifecycle.sshArguments.count, 0)
    }
}

extension IOSForegroundToolExecutorsTests {
    func testPersistedSpecialistToolCallDeniedInForegroundAndBackground() async throws {
        let bot = try SpecialistBotStore.shared.create(name: "权限-\(UUID())", instructions: "只读")
        defer { _ = try? SpecialistBotStore.shared.delete(id: bot.id) }
        let id = try XCTUnwrap(IOSOrchestrationLaunchPolicy.parseKotlinUuid(bot.conversationId))
        let (runtime, _, _) = makeRuntime()
        let params = F.makeParams(toolNames: [], tools: IOSEditableTool.declarations)
        let provider = F.makeProviderSetting()
        let background = runtime.backgroundToolExecutors(providerSetting: provider, params: params,
                                                        runId: "legacy", conversationId: id)
        for name in ["app_config", "mcp_manage"] {
            let input = name == "app_config" ? #"{"action":"list_domains"}"# : #"{"action":"list"}"#
            let call = makeToolCall(id: name, name: name, input: input)
            let pending = ChatPendingToolApproval(
                toolCall: call, providerSetting: provider, params: params,
                runId: "legacy", startedAt: 1, inputDigest: "", conversationId: id,
                baseMessages: [F.assistantMessage(parts: [call])])
            let result = await runtime.execute(.init(kind: .advanced, toolCall: call), context: pending)
            guard case .completed(let messages) = result else { return XCTFail("必须直接拒绝") }
            let tool = try XCTUnwrap(messages.last?.parts.first as? UIMessagePart.Tool)
            let output = tool.output.compactMap { ($0 as? UIMessagePart.Text)?.text }.joined()
            XCTAssertEqual(ChatToolCallParsing.jsonObject(output)?["status"] as? String, "denied")
            if let executor = background[name] {
                let outcome = await Self.executeOffMainActor(UncheckedExecuteInput(executor: executor, tool: call))
                guard case .denied = outcome else { return XCTFail("恢复后不得运行主会话工具") }
            }
        }
    }
}

extension IOSForegroundToolExecutorsTests {
    func testBotAvatarImportDeniedBeforeWorkspaceLookup() async throws {
        let (runtime, _, _) = makeRuntime()
        let disabled = IOSExecutionPolicySnapshot(
            capabilityPolicies: ["ios.workspace.file_read": IOSAgentPermissionPolicy.disabled.rawValue],
            globalAutoApproveEnabled: true, highRiskAutoApproveEnabled: true,
            execJavaScriptEnabled: false, webSearchEnabled: false)
        let owner = KotlinUuid.companion.random()
        let bot = try SpecialistBotStore.shared.create(name: "头像-\(UUID())", instructions: "整理")
        defer { _ = try? SpecialistBotStore.shared.delete(id: bot.id) }
        for (name, input) in [
            ("bot_create", #"{"name":"头像助手","instructions":"整理","avatar_path":"/workspace/missing.png"}"#),
            ("app_config", #"{"action":"set","domain":"persona_bots","id":"\#(bot.id)","values":{"avatarPath":"/workspace/missing.png"}}"#),
            ("data_manage", #"{"action":"update","domain":"bot","id":"\#(bot.id)","values":{"avatarPath":"/workspace/missing.png"}}"#)
        ] {
            let call = makeToolCall(id: name, name: name, input: input)
            let result = await IOSExecutionPolicyContext.$snapshot.withValue(disabled) {
                if name == "bot_create" {
                    return await runtime.dispatchAdvancedToolCall(call, providerSetting: F.makeProviderSetting(),
                        params: F.makeParams(toolNames: [name]), runId: "workspace-disabled", conversationId: owner)
                }
                let request = ChatPendingToolApproval(toolCall: call, providerSetting: F.makeProviderSetting(),
                    params: F.makeParams(toolNames: [name]), runId: "workspace-disabled", startedAt: 1, inputDigest: "",
                    conversationId: owner, baseMessages: [F.assistantMessage(parts: [call])], executionPolicy: disabled)
                return await runtime.executeEditable(request, input: input, confirmed: true)
            }
            let response = try XCTUnwrap(ChatToolCallParsing.jsonObject(result))
            XCTAssertEqual(response["ok"] as? Bool, false, name)
            XCTAssertTrue(response["status"] as? String == "denied" ||
                          (response["error"] as? String)?.contains("工作区") == true, "\(name): \(result)")
        }
    }
}
