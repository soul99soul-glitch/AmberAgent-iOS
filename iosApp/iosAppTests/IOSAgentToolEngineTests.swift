import XCTest
@preconcurrency import Shared
@testable import iosApp


/// Multi-turn execution, approval, request snapshots, and tool exposure.
final class IOSAgentToolEngineTests: IOSAgentToolEngineTestCase {
    func testScheduledRenderDoesNotAskModelAgainEvenOnInvalidLayout() async {
        let name = "render_native_ui"
        for kind in ["Text","Button"] {
            let input = #"{"nodes":[{"id":"root","type":"\#(kind)","bind":"/data/value"}],"data":{"value":"晴"},"fallback":"**晴**"}"#
            let task = IOSWakeTask(id: "a", requestID: "request", conversationID: "parent", sourceRunID: "source",
                origin: IOSWakeOrigin(userMessageID: "id", userText: "天气"), title: "天气", prompt: "查天气",
                createdAt: Date(), fireAt: Date(), event: nil, requiresForeground: false)
            let scope = ScheduledCardRun(taskID: task.id, runID: "r", owner: task, enabled: true)
            let provider = ParamsRecordingProvider([toolCallMessage(toolCallId: "c", toolName: name, input: input), assistantText("unexpected")])
            let executor = RecordingExecutor(scope.render(input, callID: "c"))
            let engine = IOSAgentToolEngine(provider: provider, executors: [name: executor])
            let result = await engine.run(providerSetting: makeProviderSetting(), messages: [userMessage("天气")],
                params: makeParams(tools: []).replacingTools([GenUiCatalog.shared.renderNativeUiToolDeclaration()]))
            XCTAssertEqual(provider.recordedParams.count, 1)
            XCTAssertEqual(result.messages.last?.toText(), "**晴**")
            XCTAssertEqual(IOSWakeTaskOutput.card(in: result.messages, taskID: task.id, runID: "r") != nil, kind == "Text")
        }
    }

    func testScheduledRenderResumesOnceAndMixedBatchCannotPublish() async {
        let name = "render_native_ui"
        let task = IOSWakeTask(id: "a", requestID: "req", conversationID: "p", sourceRunID: "s",
            origin: IOSWakeOrigin(userMessageID: "id", userText: "天气"), title: "天气", prompt: "查天气",
            createdAt: Date(), fireAt: Date(), event: nil, requiresForeground: false)
        let run = ScheduledCardRun(taskID: task.id, runID: "r", owner: task, enabled: true)
        let valid = #"{"nodes":[{"id":"root","type":"Text","bind":"/data/value"}],"data":{"value":"晴"},"fallback":"晴"}"#
        let params = makeParams(tools: []).replacingTools([GenUiCatalog.shared.renderNativeUiToolDeclaration()])
        for input in [valid, "{}", #"{"fallback":"   "}"#] {
            let call = toolCallMessage(toolCallId: "c", toolName: name, input: input)
            for resume in [true, false] {
                let provider = ParamsRecordingProvider([call, assistantText("unexpected")])
                let engine = IOSAgentToolEngine(provider: provider, executors: [name: RecordingExecutor(run.render(input, callID: "c"))])
                let result = await engine.run(providerSetting: makeProviderSetting(),
                    messages: [userMessage("问")] + (resume ? [call] : []), params: params)
                XCTAssertEqual(provider.recordedParams.count, resume ? 0 : 1)
                XCTAssertEqual(result.providerFailureMessage == nil, input == valid)
                XCTAssertEqual(IOSWakeTaskOutput.card(in: result.messages, taskID: "a", runID: "r") != nil, input == valid)
            }
        }
        let pending = makeMessage(role: .assistant, parts: assistantText("可读正文").parts +
            toolCallMessage(toolCallId: "p", toolName: name, input: "{}").parts)
        let recoveryProvider = ParamsRecordingProvider([assistantText("unexpected")])
        let recovery = IOSAgentToolEngine(provider: recoveryProvider, executors: [
            name: RecordingExecutor(run.render("{}", callID: "p"))])
        let resumed = await recovery.run(providerSetting: makeProviderSetting(), messages: [userMessage("问"), pending], params: params)
        XCTAssertNil(resumed.providerFailureMessage)
        XCTAssertEqual(IOSWakeTaskOutput.text(in: resumed.messages, baseline: []), "可读正文")
        XCTAssertEqual(recoveryProvider.recordedParams.count, 0)
        let parts = toolCallMessage(toolCallId: "c", toolName: name, input: valid).parts
            + toolCallMessage(toolCallId: "x", toolName: "lookup", input: "{}").parts
        let mixed = makeMessage(role: .assistant, parts: parts)
        let provider = ParamsRecordingProvider([mixed, assistantText("改口，雨")])
        let engine = IOSAgentToolEngine(provider: provider, executors: [
            name: RecordingExecutor(run.render(valid, callID: "c")), "lookup": RecordingExecutor(.filled("雨"))])
        let result = await engine.run(providerSetting: makeProviderSetting(), messages: [userMessage("问")], params: params)
        XCTAssertEqual(provider.recordedParams.count, 2)
        XCTAssertEqual(result.messages.last?.toText(), "改口，雨")
        XCTAssertNil(IOSWakeTaskOutput.card(in: result.messages, taskID: "a", runID: "r"))
    }

    @MainActor
    func testFollowChatAutomationOverridesOnlyContinuationEffort() async {
        let chat = ParamsRecordingProvider([
            toolCallMessage(toolCallId: "1", toolName: "phone_observe", input: "{}"), assistantText("done")
        ])
        let params = IOSPhoneAutomationRequestPolicyTests.params(
            modelID: "gpt-5.4", reasoning: .medium, abilities: [.tool, .reasoning],
            tools: IOSPhoneControlToolCatalog.declarations)
        let route = AutomationModelRoute(provider: makeProviderSetting(), params: params.replacingReasoningLevel(.high),
            transport: ParamsRecordingProvider([]),
            settings: IOSSharedSettingsStore(userDefaults: UserDefaults(suiteName: UUID().uuidString)!).snapshot,
            followsChat: true)
        let engine = IOSAgentToolEngine(provider: chat, executors: ["phone_observe": RecordingExecutor(.filled("ok"))],
            ledgerRunId: "phone", automationModel: { _ in route }, phoneAutomaticReasoning: true,
            phoneSessionIsActive: { _ in true })
        _ = await engine.run(providerSetting: makeProviderSetting(), messages: [userMessage("ask")], params: params)
        XCTAssertEqual(chat.recordedParams.map(\.reasoningLevel), [.low, .high])
    }

    @MainActor
    func testAutomationContinuationUsesSeparateProviderAndReturnsToChat() async throws {
        for (first, finish) in [("phone_observe", "phone_return_to_amber"), ("wm_click", "wm_run_goal")] {
            let chat = ParamsRecordingProvider([
                toolCallMessage(toolCallId: "1", toolName: first, input: "{}"), assistantText("done")
            ])
            let auxiliary = ParamsRecordingProvider([toolCallMessage(toolCallId: "2", toolName: finish, input: "{}")])
            let route = AutomationModelRoute(provider: makeProviderSetting(),
                params: makeParams(tools: []).replacingReasoningLevel(.high), transport: auxiliary,
                settings: IOSSharedSettingsStore(userDefaults: UserDefaults(suiteName: UUID().uuidString)!).snapshot)
            let engine = IOSAgentToolEngine(provider: chat, executors: [
                first: RecordingExecutor(.filled("observed")),
                finish: RecordingExecutor(.filled(#"{"status":"completed"}"#))
            ], automationModel: { _ in route })
            let params = makeParams(tools: []).replacingTools(IOSPhoneControlToolCatalog.declarations).replacingReasoningLevel(.low)
            let result = await engine.run(providerSetting: makeProviderSetting(), messages: [userMessage("ask")], params: params)
            XCTAssertEqual(result.messages.last?.toText(), "done")
            XCTAssertEqual(chat.recordedParams.map(\.reasoningLevel), [.low, .low])
            XCTAssertEqual(auxiliary.recordedParams.map(\.reasoningLevel), [.high])
            XCTAssertEqual(auxiliary.recordedParams.first?.tools.map(\.name), params.tools.map(\.name))
        }
    }

    @MainActor
    func testAutomationHonorsToolBudgetAndFinalUploadWindowWithoutRepeatingPreparation() async throws {
        let settings = IOSSharedSettingsStore(userDefaults: UserDefaults(suiteName: UUID().uuidString)!).snapshot
        let tools = IOSPhoneControlToolCatalog.declarations.filter { $0.name == "phone_observe" }
        XCTAssertFalse(tools.isEmpty)
        for (budgetLimit, chatWindow, automationWindow, useAutomation) in [
            (1, 128_000, 128_000, false), (2, 128_000, 8_000, false), (2, 8_000, 128_000, true)
        ] {
            let budget = ChatRunKernelAdapter.ToolRoundBudget(limit: budgetLimit)
            let chat = ParamsRecordingProvider([
                toolCallMessage(toolCallId: "1", toolName: "phone_observe", input: "{}"), assistantText("chat")
            ])
            let auxiliary = ParamsRecordingProvider([assistantText("automation")])
            let route = AutomationModelRoute(provider: makeProviderSetting(),
                params: makeParams(tools: [], window: KotlinInt(value: Int32(automationWindow))),
                transport: auxiliary, settings: settings)
            let preparations = AssistantTextRecorder()
            let engine = IOSAgentToolEngine(provider: chat, executors: ["phone_observe": RecordingExecutor(.filled("observed"))],
                automationModel: { _ in budget.automationRoute { route } })
            let params = makeParams(tools: [], window: KotlinInt(value: Int32(chatWindow))).replacingTools(tools)
            let result = await engine.run(providerSetting: makeProviderSetting(), messages: [userMessage("ask")],
                params: params, prepareRequestMessages: { messages in
                    preparations.append("prepared")
                    if messages.last?.role == .assistant && chatWindow > 8_000 {
                        return [UIMessage.companion.system(prompt: String(repeating: "abcd ", count: 12_000))] + messages
                    }
                    return messages
                }, preemptToolBatch: { _ in budget.admit() ? nil : "budget exhausted" })
            XCTAssertEqual(result.messages.last?.toText(), useAutomation ? "automation" : "chat")
            XCTAssertEqual(preparations.snapshot.count, 2)
            XCTAssertEqual(chat.recordedParams.count, useAutomation ? 1 : 2)
            XCTAssertEqual(auxiliary.recordedParams.count, useAutomation ? 1 : 0)
            XCTAssertEqual(budget.usedCount, 1)
            if useAutomation {
                XCTAssertEqual(auxiliary.recordedParams.first?.tools.map(\.name), tools.map(\.name))
            }
        }
    }

    func testAutomationChecksEveryMediaPartAndEscalatesDeepCorrections() {
        let image = UIMessagePart.Image(url: "fixture", metadata: nil)
        let audio = UIMessagePart.Audio(url: "fixture", fileName: "a.m4a", mime: "audio/mp4", metadata: nil)
        let video = UIMessagePart.Video(url: "fixture", mime: "video/mp4", metadata: nil)
        func output(_ parts: [UIMessagePart]) -> UIMessage {
            makeMessage(role: .assistant, parts: [UIMessagePart.Tool(toolCallId: "1", toolName: "phone_run_goal",
                input: "{}", output: parts, approvalState: ToolApprovalState.Auto.shared, streamIndex: nil, metadata: nil)])
        }
        let vision = makeParams(tools: [], inputs: [.text, .image]).model
        let all = makeParams(tools: [], inputs: [.text, .image, .audio, .video]).model
        for media in [audio, video] as [UIMessagePart] {
            let direct = makeMessage(role: .user, parts: [image, media])
            XCTAssertFalse(AutomationModelRoute.accepts([direct], model: vision))
            XCTAssertFalse(AutomationModelRoute.accepts([output([image, media])], model: vision))
            XCTAssertTrue(AutomationModelRoute.accepts([direct, output([media])], model: all))
        }
        for code in ["loop_detected", "oscillation", "correction_limit", "user_redirected", "task_stopped", "page_changed"] {
            let body = #"{"status":"handback","reason_code":"\#(code)"}"#
            XCTAssertEqual(AutomationModelRoute.continuesAutomation([output([UIMessagePart.Text(text: body, metadata: nil)])]),
                           code == "page_changed", code)
        }
    }

    // MARK: - Tests

    @MainActor
    func testCurrentTimeIsAddedOnlyAfterUploadPreparation() async throws {
        let defaults = UserDefaults.standard
        let key = IOSCurrentTimeInjectionSettings.defaultsKey
        let originalSetting = defaults.object(forKey: key)
        defer { defaults.set(originalSetting, forKey: key) }
        let system = UIMessage.companion.system(prompt: "Stable instructions")
        let user = userMessage("现在几点？")

        for enabled in [true, false] {
            IOSCurrentTimeInjectionSettings.setEnabled(enabled)
            let provider = ParamsRecordingProvider([assistantText("回复")])
            let engine = IOSAgentToolEngine(
                provider: provider, executors: [:], configuration: .init(includesCurrentTimeContext: true)
            )
            let result = await engine.run(
                providerSetting: makeProviderSetting(), messages: [system, user], params: makeParams(tools: []),
                prepareRequestMessages: { messages in
                    XCTAssertFalse(messages.contains { $0.toText().contains("<current_time>") })
                    return messages
                }
            )
            let request = try XCTUnwrap(provider.recordedMessages.first)
            XCTAssertEqual(request.filter { $0.role == .system }.map { $0.toText() }, ["Stable instructions"])
            XCTAssertEqual(request.last(where: { $0.role == .user })?.toText().hasPrefix("<current_time>"), enabled)
            XCTAssertEqual(result.messages.first(where: { $0.role == .user })?.toText(), "现在几点？")
        }
    }

    @MainActor
    func testForegroundPreservesUserReasoningAcrossRoundsWithoutRouterOrWorkerOverride() async {
        let provider = ParamsRecordingProvider([
            toolCallMessage(toolCallId: "tier-test", toolName: "echo", input: "{}"), assistantText("done")
        ])
        let engine = IOSAgentToolEngine(provider: provider, executors: ["echo": RecordingExecutor(.filled("done"))],
                                        configuration: .init(fastFirstReasoning: true, workerReasoningName: "HIGH"))
        _ = await engine.run(providerSetting: makeProviderSetting(), messages: [userMessage("ask")],
                             params: makeParams(tools: []).replacingReasoningLevel(.low))
        XCTAssertEqual(provider.recordedParams.map(\.reasoningLevel), [.low, .low])
        XCTAssertTrue(provider.recordedMessages.last?.flatMap(\.parts).contains { $0 is UIMessagePart.Tool } ?? false,
                      "当前任务的后续工具轮必须保留自身工具上下文")

        let disabledProvider = ParamsRecordingProvider([assistantText("done")])
        let disabledEngine = IOSAgentToolEngine(provider: disabledProvider, executors: [:],
                                                configuration: .init(fastFirstReasoning: true, workerReasoningName: "HIGH"))
        _ = await disabledEngine.run(providerSetting: makeProviderSetting(), messages: [userMessage("ask")],
                                     params: makeParams(tools: []))
        XCTAssertEqual(disabledProvider.recordedParams.map(\.reasoningLevel), [.off])
        let resumedProvider = ParamsRecordingProvider([assistantText("done")])
        let resumedEngine = IOSAgentToolEngine(provider: resumedProvider, executors: [:],
            configuration: .init(fastFirstReasoning: true, workerReasoningName: "HIGH", resumesWorker: true))
        _ = await resumedEngine.run(providerSetting: makeProviderSetting(), messages: [userMessage("ask")],
                                    params: makeParams(tools: []).replacingReasoningLevel(.medium))
        XCTAssertEqual(resumedProvider.recordedParams.map(\.reasoningLevel), [.medium], "审批恢复保留用户选择的推理档位")
        let fallbackProvider = ParamsRecordingProvider([
            toolCallMessage(toolCallId: "tier-fallback", toolName: "echo", input: "{}"), assistantText("done")
        ])
        let fallbackEngine = IOSAgentToolEngine(provider: fallbackProvider, executors: ["echo": RecordingExecutor(.filled("done"))],
            configuration: .init(fastFirstReasoning: true, workerReasoningName: "MEDIUM"))
        _ = await fallbackEngine.run(providerSetting: makeProviderSetting(), messages: [userMessage("ask")],
                                     params: makeParams(tools: []).replacingReasoningLevel(.xhigh))
        XCTAssertEqual(fallbackProvider.recordedParams.map(\.reasoningLevel), [.xhigh, .xhigh])
        XCTAssertEqual(IOSSubAgentModelPool.preferredReasoning(in: [.auto_, .medium, .xhigh, .high]), .high)
        XCTAssertEqual(IOSSubAgentModelPool.preferredReasoning(in: [.auto_, .medium, .xhigh]), .xhigh)
        XCTAssertEqual(IOSSubAgentModelPool.preferredReasoning(in: [.auto_, .medium]), .medium)
        XCTAssertEqual(IOSSubAgentModelPool.preferredReasoning(in: [.low, .off]), .low)
        XCTAssertEqual(IOSSubAgentModelPool.preferredReasoning(in: [.auto_, .medium, .xhigh, .high], fallback: .xhigh), .xhigh)
        XCTAssertEqual(IOSSubAgentModelPool.preferredReasoning(in: [.auto_, .medium, .xhigh, .high], fallback: .auto_), .auto_)
    }

    @MainActor
    func testActivePhoneSessionPreservesUserHighReasoningWithoutIndiscriminateLowOverride() async {
        let provider = ParamsRecordingProvider([
            toolCallMessage(toolCallId: "launch-duo", toolName: "phone_act", input: #"{"action":"launch","bundle_id":"com.example.App"}"#),
            assistantText("done")
        ])
        let launchExecutor = RecordingExecutor(.filled(#"{"outcome":"completed"}"#))
        let engine = IOSAgentToolEngine(
            provider: provider,
            executors: ["phone_act": launchExecutor],
            configuration: .init(fastFirstReasoning: true, routerReasoningName: "OFF", workerReasoningName: "HIGH"),
            ledgerRunId: "phone-run-1",
            phoneAutomaticReasoning: false,
            phoneSessionIsActive: { runID in
                runID == "phone-run-1" && !launchExecutor.calls.isEmpty
            }
        )
        let phoneParams = IOSPhoneAutomationRequestPolicyTests.params(
            modelID: "deepseek-flash",
            reasoning: .high,
            abilities: [.tool, .reasoning],
            tools: IOSPhoneControlToolCatalog.declarations
        )
        _ = await engine.run(
            providerSetting: makeProviderSetting(),
            messages: [userMessage("帮我操作手机")],
            params: phoneParams
        )
        XCTAssertEqual(provider.recordedParams.map(\.reasoningLevel), [.high, .high],
                       "多步手机操控必须尊重用户选择的 .high 推理档位，不得因手机会话活跃而无差别降为 .low")
    }

    func testLastAllowedToolRoundLeavesSteerQueuedForTheNextRun() async {
        actor DrainCounter {
            var count = 0
            func hit() { count += 1 }
        }
        let counter = DrainCounter()
        let queued = IOSMailboxDrainResult(values: [userMessage("queued instruction")])
        let provider = ScriptedProvider([toolCallMessage(toolCallId: "last-step", toolName: "echo", input: "{}")])
        let engine = IOSAgentToolEngine(provider: provider, executors: ["echo": RecordingExecutor(.filled("done"))],
            configuration: .init(maxSteps: 1))
        let result = await engine.run(providerSetting: makeProviderSetting(), messages: [userMessage("start")],
            params: makeParams(tools: ["echo"]), drainSteer: {
                await counter.hit()
                return queued.values
            })
        let drainCount = await counter.count
        XCTAssertEqual(drainCount, 0)
        XCTAssertEqual(provider.callCount, 1)
        XCTAssertTrue(result.hitStepLimit)
        XCTAssertFalse(result.messages.contains(where: { $0.id == queued.values[0].id }))
    }

    func testLoopExecutesThenTerminatesWhenNoToolCallsRemain() async {
        // script: [tool_call(echo, "{}"), text("done")]
        let provider = ScriptedProvider([
            toolCallMessage(toolCallId: "tc-1", toolName: "echo", input: "{}"),
            assistantText("done")
        ])
        let executor = RecordingExecutor(.filled("{\"ok\":true}"))
        let engine = IOSAgentToolEngine(
            provider: provider,
            executors: ["echo": executor],
            configuration: .init(maxSteps: 4)
        )

        let result = await engine.run(
            providerSetting: makeProviderSetting(),
            messages: [userMessage("hi")],
            params: makeParams(tools: ["echo"])
        )

        XCTAssertEqual(provider.callCount, 2, "engine should call provider once for the tool turn and once for the final text turn")
        XCTAssertEqual(executor.calls.count, 1)
        XCTAssertEqual(executor.calls.first?.name, "echo")
        XCTAssertNil(result.pendingApproval)
        XCTAssertFalse(result.hitStepLimit)
        XCTAssertEqual(result.stepsExecuted, 2)
        // Final message is the "done" assistant turn.
        let last = result.messages.last
        XCTAssertEqual(last?.role, MessageRole.assistant)
        XCTAssertTrue(last?.parts.first is UIMessagePart.Text)
    }

    func testEveryProviderRoundRecordsPreparedRequestSnapshot() async {
        let provider = ScriptedProvider([
            toolCallMessage(toolCallId: "tc-1", toolName: "echo", input: "{}"),
            assistantText("done"),
        ])
        let ledger = RecordingLedger()
        let engine = IOSAgentToolEngine(
            provider: provider,
            executors: ["echo": RecordingExecutor(.filled("{\"ok\":true}"))],
            configuration: .init(maxSteps: 4),
            ledger: ledger,
            ledgerRunId: "request-snapshot-run"
        )
        let compact = makeMessage(
            role: MessageRole.system,
            parts: [UIMessagePart.Text(
                text: "[Conversation compact handoff: compact-42]\n\nsummary",
                metadata: nil
            )]
        )
        let compactBox = IOSMailboxDrainResult(values: [compact])

        _ = await engine.run(
            providerSetting: makeProviderSetting(),
            messages: [userMessage("private request text")],
            params: makeParams(tools: ["echo"]),
            prepareRequestMessages: { messages in compactBox.values + messages }
        )

        let snapshots = await ledger.snapshots()
        XCTAssertEqual(provider.callCount, 2)
        XCTAssertEqual(snapshots.map(\.roundIndex), [1, 2])
        XCTAssertEqual(snapshots.map(\.compactionRefs), [["compact-42"], ["compact-42"]])
        // This fixture intentionally cannot construct a bridged Kotlin Tool,
        // so the actual outbound tool catalog is empty even though the scripted
        // provider returns an `echo` call.
        XCTAssertEqual(snapshots.map(\.toolNames), [[], []])
        XCTAssertTrue(snapshots.allSatisfy { $0.toolCatalogDigest.count == 64 })
        XCTAssertNotEqual(snapshots[0].requestDigest, snapshots[1].requestDigest)
        XCTAssertTrue(snapshots.allSatisfy { $0.requestDigest.count == 64 })
    }

    func testRequestSnapshotWriteFailurePreventsProviderInvocation() async {
        let provider = ScriptedProvider([assistantText("must not run")])
        let ledger = RecordingLedger(requestSnapshotResult: false)
        let engine = IOSAgentToolEngine(
            provider: provider,
            executors: [:],
            ledger: ledger,
            ledgerRunId: "request-snapshot-failure"
        )

        let result = await engine.run(
            providerSetting: makeProviderSetting(),
            messages: [userMessage("hello")],
            params: makeParams(tools: [])
        )

        XCTAssertEqual(provider.callCount, 0)
        XCTAssertEqual(result.providerFailureMessage, "request snapshot ledger write failed")
    }

    func testNativePromptTranscriptAttachesTransitionToAssistantAndReplaysNextRound() async {
        let provider = ParamsRecordingProvider([
            toolCallMessage(toolCallId: "tc-1", toolName: "echo", input: "{}"),
            assistantText("second"),
        ])
        let engine = IOSAgentToolEngine(
            provider: provider,
            executors: ["echo": RecordingExecutor(.filled("{\"ok\":true}"))]
        )
        let result = await engine.run(
            providerSetting: makePromptTranscriptProviderSetting(),
            messages: [userMessage("hello")],
            params: makePromptTranscriptParams(),
            prepareRequestMessages: { messages in
                [PromptTranscript.shared.sectionMessage(name: "system", text: "stable instructions")] + messages
            }
        )

        XCTAssertNil(result.providerFailureMessage)
        guard let assistant = result.messages.first(where: { $0.role == MessageRole.assistant }) else {
            return XCTFail("native transcript test must produce an assistant response")
        }
        XCTAssertNotNil(PromptTranscript.shared.event(message: assistant))
        guard provider.recordedMessages.count >= 2 else {
            return XCTFail("tool round must be followed by a second provider round")
        }
        XCTAssertTrue(
            provider.recordedMessages[1].contains { message in
                message.role == MessageRole.system && message.toText().contains("amber_section")
            }
        )
    }

    @MainActor
    func testApprovalToolResultPreservesPromptTranscriptEventOnPureToolAssistant() {
        let runtime = ChatToolRuntime(
            settingsStore: SettingsStore(),
            sharedSettings: IOSSharedSettingsStore(),
            localToolExecutor: nil,
            searchTransport: IOSURLSessionSearchHTTPTransport(),
            mcpManager: IOSMcpManager(serverProvider: { [] })
        )
        let user = userMessage("approve this")
        let prepared = PromptTranscript.shared.prepare(
            canonicalMessages: [user],
            preparedMessages: [
                PromptTranscript.shared.sectionMessage(name: "system", text: "stable instructions"),
                user,
            ],
            tools: []
        )
        let toolMessage = toolCallMessage(toolCallId: "approval-tool", toolName: "search_web", input: "{}")
        let recorded = PromptTranscript.shared.recordResponse(message: toolMessage, request: prepared)
        let target = recorded.parts.compactMap { $0 as? UIMessagePart.Tool }.first!

        let finished = runtime.messagesByFinishingToolCall(
            target,
            outputText: #"{"ok":true}"#,
            in: [user, recorded]
        )

        guard let assistant = finished.last(where: { $0.role == MessageRole.assistant }) else {
            return XCTFail("approval finisher must retain the assistant tool message")
        }
        XCTAssertNotNil(PromptTranscript.shared.event(message: assistant))
        XCTAssertFalse(
            assistant.parts.compactMap { $0 as? UIMessagePart.Tool }.first?.output.isEmpty ?? true
        )
    }

    func testProviderFailureIsExposedWithoutParsingTheTranscript() async {
        let engine = IOSAgentToolEngine(provider: ThrowingProvider(), executors: [:])

        let result = await engine.run(
            providerSetting: makeProviderSetting(),
            messages: [userMessage("hello")],
            params: makeParams(tools: [])
        )

        XCTAssertEqual(result.providerFailureMessage, "upstream unavailable")
        XCTAssertFalse(result.hitOutputLimit)
        XCTAssertTrue(result.messages.last?.toText().contains("[engine] provider error") == true)
    }

    func testToolOutputFilledInPlaceWithExecutorResult() async {
        let provider = ScriptedProvider([
            toolCallMessage(toolCallId: "tc-1", toolName: "echo", input: "{\"q\":\"x\"}"),
            assistantText("after")
        ])
        let executor = RecordingExecutor(.filled("{\"answer\":42}"))
        let engine = IOSAgentToolEngine(
            provider: provider,
            executors: ["echo": executor],
            configuration: .init(maxSteps: 4)
        )

        let result = await engine.run(
            providerSetting: makeProviderSetting(),
            messages: [userMessage("ask")],
            params: makeParams(tools: ["echo"])
        )

        // The tool-call assistant message (now second in the list, after the
        // user message) must have its tool output filled.
        let toolMessage = result.messages[1]
        let toolPart = toolMessage.parts.compactMap { $0 as? UIMessagePart.Tool }.first
        XCTAssertNotNil(toolPart)
        XCTAssertFalse(toolPart?.output.isEmpty ?? true, "tool output must be filled after execution")
        let outputText = toolPart?.output.compactMap { $0 as? UIMessagePart.Text }.first?.text
        XCTAssertEqual(outputText, "{\"answer\":42}")
    }

    @MainActor
    func testForegroundProviderCreateRedactsCanonicalInputAndNextRequest() async throws {
        let defaults = UserDefaults(suiteName: "ProviderEngine-\(UUID().uuidString)")!
        let store = IOSSharedSettingsStore(userDefaults: defaults)
        let runtime = ChatToolRuntime(
            settingsStore: SettingsStore(userDefaults: defaults), sharedSettings: store,
            localToolExecutor: nil, searchTransport: IOSURLSessionSearchHTTPTransport(),
            mcpManager: IOSMcpManager(serverProvider: { [] })
        )
        let secret = "sk-test-engine-private-key"
        let call = toolCallMessage(
            toolCallId: "create-provider", toolName: "provider_config_create",
            input: #"{"name":"Engine Provider","base_url":"https://example.test/v1","api_key":"\#(secret)"}"#
        )
        let messages = [userMessage("configure"), call]
        let provider = ParamsRecordingProvider([call, assistantText("done")])
        let params = makeParams(tools: []).replacingTools(
            ToolKt.iosToolDeclarations(names: ["provider_config_create"])
        )
        let setting = makeProviderSetting()
        let prompts = ChatToolRuntime.IOSForegroundApprovalPromptBox()
        let policy = IOSExecutionPolicySnapshot(
            capabilityPolicies: [:], globalAutoApproveEnabled: false,
            highRiskAutoApproveEnabled: true, execJavaScriptEnabled: false, webSearchEnabled: false
        )
        let executors = runtime.foregroundToolExecutors(
            providerSetting: setting, params: params,
            runId: "provider-engine", startedAt: 1, inputDigest: "test", conversationId: nil,
            toolExposureBridge: nil, baseMessagesProvider: { messages },
            approvalPromptBox: prompts, executionPolicy: policy
        )
        let engine = IOSAgentToolEngine(provider: provider, executors: executors)
        let paused = await engine.run(providerSetting: setting, messages: [messages[0]], params: params)
        let approval = try XCTUnwrap(paused.pendingApproval)
        XCTAssertFalse(store.snapshot.providers.contains { $0.name == "Engine Provider" })
        guard case .mcp(let request) = prompts.take(approval.toolCallId) else {
            return XCTFail("Creating a provider with credentials must ask for confirmation")
        }
        XCTAssertFalse(request.argumentsPreview.contains(secret))
        let tool = try XCTUnwrap(paused.messages.last?.getTools().first { $0.toolCallId == approval.toolCallId })
        let pending = ChatPendingToolApproval(
            toolCall: tool, providerSetting: setting, params: params, runId: "provider-engine",
            startedAt: 1, inputDigest: "test", conversationId: nil, baseMessages: paused.messages,
            executionPolicy: policy
        )
        // Hand the immutable KMP snapshot to the engine once, with no concurrent readers.
        nonisolated(unsafe) let approved = await runtime.finishMcpApproval(pending: pending, allow: true)
        let result = await engine.run(providerSetting: setting, messages: approved, params: params)
        let saved = try XCTUnwrap(store.snapshot.providers.first { $0.name == "Engine Provider" } as? ProviderSetting.OpenAI)
        defer { _ = store.removeProvider(providerId: saved.id.description()) }
        XCTAssertEqual(saved.apiKey, secret, "execution must still receive the original key")
        XCTAssertEqual(provider.recordedMessages.count, 2)
        for transcript in [result.messages, try XCTUnwrap(provider.recordedMessages.last)] {
            let tool = try XCTUnwrap(transcript.flatMap(\.parts).compactMap { $0 as? UIMessagePart.Tool }.first)
            XCTAssertFalse(tool.input.contains(secret))
            XCTAssertTrue(tool.input.contains("****"))
        }
    }

    func testMultipleToolCallsInOneTurnAreAllExecutedBeforeNextRound() async {
        // One assistant turn carrying TWO tool calls, then a final text turn.
        let twoToolMessage = makeMessage(
            role: MessageRole.assistant,
            parts: [
                UIMessagePart.Tool(toolCallId: "a", toolName: "echo", input: "{}", output: [], approvalState: ToolApprovalState.Auto.shared, streamIndex: nil, metadata: nil),
                UIMessagePart.Tool(toolCallId: "b", toolName: "echo", input: "{}", output: [], approvalState: ToolApprovalState.Auto.shared, streamIndex: nil, metadata: nil)
            ]
        )
        let provider = ScriptedProvider([twoToolMessage, assistantText("done")])
        let executor = RecordingExecutor(.filled("{\"ok\":true}"))
        let engine = IOSAgentToolEngine(
            provider: provider,
            executors: ["echo": executor],
            configuration: .init(maxSteps: 4)
        )

        let result = await engine.run(
            providerSetting: makeProviderSetting(),
            messages: [userMessage("both")],
            params: makeParams(tools: ["echo"])
        )

        XCTAssertEqual(executor.calls.count, 2, "both tool calls in the turn must execute")
        let toolMessage = result.messages[1]
        let toolParts = toolMessage.parts.compactMap { $0 as? UIMessagePart.Tool }
        XCTAssertEqual(toolParts.count, 2)
        XCTAssertTrue(toolParts.allSatisfy { !$0.output.isEmpty }, "both tool outputs must be filled")
    }

    func testHitStepLimitWhenModelKeepsEmittingToolCalls() async {
        // Script always returns a fresh tool call (queue of 10 > maxSteps 3).
        // Arguments differ per call (`{"i":N}`) so this exercises step-limit
        // exhaustion specifically — with identical arguments, IOSToolLoopGuard
        // (I-5) would now stop the run on the 3rd repeat before maxSteps is
        // ever reached, which is a different (and separately tested) terminal.
        let endless = (0..<10).map { toolCallMessage(toolCallId: "tc-\($0)", toolName: "echo", input: "{\"i\":\($0)}") }
        let provider = ScriptedProvider(endless)
        let executor = RecordingExecutor(.filled("{}"))
        let engine = IOSAgentToolEngine(
            provider: provider,
            executors: ["echo": executor],
            configuration: .init(maxSteps: 3)
        )

        let result = await engine.run(
            providerSetting: makeProviderSetting(),
            messages: [userMessage("loop")],
            params: makeParams(tools: ["echo"])
        )

        XCTAssertTrue(result.hitStepLimit, "engine must stop at maxSteps when tool calls keep coming")
        XCTAssertEqual(result.stepsExecuted, 3)
    }

    func testApprovalPauseSurfacesPendingApprovalAndStopsLoop() async {
        let provider = ScriptedProvider([
            toolCallMessage(toolCallId: "tc-1", toolName: "sensitive", input: "{}"),
            assistantText("should-not-reach")
        ])
        let executor = RecordingExecutor(.needsApproval("requires foreground confirmation"))
        let engine = IOSAgentToolEngine(
            provider: provider,
            executors: ["sensitive": executor],
            configuration: .init(maxSteps: 4, honorApprovalPause: true)
        )

        let result = await engine.run(
            providerSetting: makeProviderSetting(),
            messages: [userMessage("ask")],
            params: makeParams(tools: ["sensitive"])
        )

        XCTAssertEqual(provider.callCount, 1, "loop must stop after the approval-requesting turn")
        XCTAssertEqual(result.pendingApproval?.toolName, "sensitive")
        XCTAssertEqual(result.pendingApproval?.reason, "requires foreground confirmation")
        XCTAssertFalse(result.hitStepLimit)
    }

    func testApprovalPausePreservesEarlierOutputsFromSameBatch() async {
        let mixedToolMessage = makeMessage(
            role: MessageRole.assistant,
            parts: [
                UIMessagePart.Tool(
                    toolCallId: "search",
                    toolName: "search_web",
                    input: "{}",
                    output: [],
                    approvalState: ToolApprovalState.Auto.shared,
                    streamIndex: nil,
                    metadata: nil
                ),
                UIMessagePart.Tool(
                    toolCallId: "approval",
                    toolName: "ask_user",
                    input: "{}",
                    output: [],
                    approvalState: ToolApprovalState.Auto.shared,
                    streamIndex: nil,
                    metadata: nil
                )
            ]
        )
        let provider = ScriptedProvider([mixedToolMessage, assistantText("should-not-reach")])
        let searchExecutor = RecordingExecutor(.filled("{\"results\":[\"source\"]}"))
        let approvalExecutor = RecordingExecutor(.needsApproval("requires user choice"))
        let engine = IOSAgentToolEngine(
            provider: provider,
            executors: [
                "search_web": searchExecutor,
                "ask_user": approvalExecutor
            ],
            configuration: .init(maxSteps: 4, honorApprovalPause: true)
        )

        let result = await engine.run(
            providerSetting: makeProviderSetting(),
            messages: [userMessage("search, then ask")],
            params: makeParams(tools: ["search_web", "ask_user"])
        )

        XCTAssertEqual(provider.callCount, 1)
        XCTAssertEqual(searchExecutor.calls.count, 1)
        XCTAssertEqual(approvalExecutor.calls.count, 1)
        XCTAssertEqual(result.pendingApproval?.toolName, "ask_user")

        let toolParts = result.messages[1].parts.compactMap { $0 as? UIMessagePart.Tool }
        let searchOutput = toolParts
            .first { $0.toolCallId == "search" }?
            .output.compactMap { $0 as? UIMessagePart.Text }.first?.text
        let approvalOutput = toolParts.first { $0.toolCallId == "approval" }?.output
        XCTAssertEqual(searchOutput, "{\"results\":[\"source\"]}")
        XCTAssertTrue(approvalOutput?.isEmpty == true)
    }

    func testDeniedAndFailedToolsProduceHonestOutputNotApproval() async throws {
        let twoToolMessage = makeMessage(
            role: MessageRole.assistant,
            parts: [
                UIMessagePart.Tool(toolCallId: "d", toolName: "deniedTool", input: "{}", output: [], approvalState: ToolApprovalState.Auto.shared, streamIndex: nil, metadata: nil),
                UIMessagePart.Tool(toolCallId: "f", toolName: "failedTool", input: "{}", output: [], approvalState: ToolApprovalState.Auto.shared, streamIndex: nil, metadata: nil)
            ]
        )
        let provider = ScriptedProvider([twoToolMessage, assistantText("done")])
        let deniedExecutor = RecordingExecutor(.denied("policy blocks this"))
        let failedExecutor = RecordingExecutor(.failed("network down"))
        let engine = IOSAgentToolEngine(
            provider: provider,
            executors: ["deniedTool": deniedExecutor, "failedTool": failedExecutor],
            configuration: .init(maxSteps: 4)
        )

        let result = await engine.run(
            providerSetting: makeProviderSetting(),
            messages: [userMessage("ask")],
            params: makeParams(tools: ["deniedTool", "failedTool"])
        )

        XCTAssertNil(result.pendingApproval, "denial/failure must not pause the loop")
        let toolMessage = result.messages[1]
        let toolParts = toolMessage.parts.compactMap { $0 as? UIMessagePart.Tool }
        for (id, reason, status) in [("d", "policy blocks this", "denied"), ("f", "network down", "failed")] {
            let tool = try XCTUnwrap(toolParts.first { $0.toolCallId == id })
            let text = try XCTUnwrap((tool.output.first as? UIMessagePart.Text)?.text)
            let data = try XCTUnwrap(text.data(using: .utf8))
            let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual(payload["ok"] as? Bool, false)
            XCTAssertEqual(payload["status"] as? String, status)
            XCTAssertEqual(ChatToolOutputFormatter.failureReason(from: tool.output), reason)
        }
    }

    func testUnregisteredToolProducesFailureOutput() async {
        let provider = ScriptedProvider([
            toolCallMessage(toolCallId: "tc-1", toolName: "ghost", input: "{}"),
            assistantText("done")
        ])
        // No executor registered for "ghost".
        let engine = IOSAgentToolEngine(
            provider: provider,
            executors: [:],
            configuration: .init(maxSteps: 4)
        )

        let result = await engine.run(
            providerSetting: makeProviderSetting(),
            messages: [userMessage("ask")],
            params: makeParams(tools: ["ghost"])
        )

        let toolPart = result.messages[1].parts.compactMap { $0 as? UIMessagePart.Tool }.first
        XCTAssertNotNil(toolPart)
        XCTAssertEqual(
            ChatToolOutputFormatter.failureReason(from: toolPart?.output ?? []),
            "[engine] no executor registered for tool `ghost`"
        )
    }

    func testToolSearchHitIsDeclaredOnNextEngineRoundViaRunBridge() async {
        let declarations = fullIosDeclarations()
        let bridge = IosToolExposureBridge(tools: declarations)
        XCTAssertTrue(bridge.lazyModeEnabled())
        XCTAssertFalse(bridge.visibleTools().map(\.name).contains("wm_type"))

        // Round 1: the model calls tool_search (executed locally through the
        // real bridge, which exposes wm_type). Round 2: plain text "done".
        let provider = ParamsRecordingProvider([
            toolCallMessage(toolCallId: "ts-1", toolName: "tool_search", input: #"{"query":"wm_type","limit":1}"#),
            assistantText("done")
        ])
        let engine = IOSAgentToolEngine(
            provider: provider,
            executors: ["tool_search": BridgeToolSearchExecutor(bridge: bridge)]
        )
        let model = Model(
            modelId: "engine-exposure-test",
            displayName: "engine-exposure-test",
            id: KotlinUuid.companion.random(),
            type: ModelType.chat,
            customHeaders: [],
            customBodies: [],
            inputModalities: [],
            outputModalities: [],
            abilities: [],
            tools: Set<BuiltInTools>(),
            contextWindowTokens: nil,
            providerOverwrite: nil
        )
        let params = TextGenerationParams(
            model: model,
            temperature: nil,
            topP: nil,
            maxTokens: nil,
            tools: bridge.visibleTools(),
            reasoningLevel: .off,
            customHeaders: [],
            customBody: []
        )

        let result = await engine.run(
            providerSetting: makeProviderSetting(),
            messages: [userMessage("use wm_type")],
            params: params,
            toolExposureBridge: bridge
        )

        XCTAssertNil(result.pendingApproval)
        XCTAssertFalse(result.wasCancelled)
        XCTAssertFalse(result.hitStepLimit)
        XCTAssertGreaterThanOrEqual(provider.recordedParams.count, 2, "engine must run a second model round after tool_search")
        let secondRoundNames = Set(provider.recordedParams[1].tools.map(\.name))
        XCTAssertTrue(
            secondRoundNames.contains("wm_type"),
            "the tool_search hit must be declared on the NEXT engine round's params"
        )
        XCTAssertTrue(secondRoundNames.contains("wm_visual_read"))
        XCTAssertFalse(secondRoundNames.contains("wm_screenshot"))
        XCTAssertFalse(
            result.messages.contains { message in
                message.parts.contains { ($0 as? UIMessagePart.Tool)?.output.isEmpty == true }
            },
            "all tool calls must be filled before the engine stops"
        )
    }

    // MARK: - M2: 每轮 replacingTools 后 executor 表重建（命中工具下一轮可执行）

    /// 红测试对应缺陷：executors 在 job 启动时按初始 params 注册一次，P0-a Fix C
    /// 每轮刷新 params 后命中工具「可声明不可执行」（[engine] no executor registered）。
    /// 修复后：传了 toolExposureBridge + executorRebuilder 的路径每轮重建表，
    /// mock 宿主断言第二轮 wm_type 真实被调用。
    @MainActor
    func testExposedToolGetsExecutorOnNextRoundViaRebuilder() async {
        let declarations = fullIosDeclarations()
        let bridge = IosToolExposureBridge(tools: declarations)
        XCTAssertTrue(bridge.lazyModeEnabled())
        XCTAssertFalse(bridge.visibleTools().map(\.name).contains("wm_type"))

        // 第一轮 tool_search 命中 wm_type；第二轮模型直接调 wm_type；第三轮收尾。
        let provider = ParamsRecordingProvider([
            toolCallMessage(toolCallId: "ts-1", toolName: "tool_search", input: #"{"query":"wm_type","limit":1}"#),
            toolCallMessage(toolCallId: "wm-1", toolName: "wm_type", input: #"{"keys":"hello"}"#),
            assistantText("done")
        ])
        let wmTypeExecutor = RecordingExecutor(.filled("{\"ok\":true,\"typed\":true}"))
        // 与后台协调器同构的注册入口：按当轮 params.tools 注册（闭包捕获当轮 params）。
        let rebuilder: @MainActor (TextGenerationParams) -> [String: any IOSToolExecutor] = { params in
            var executors: [String: any IOSToolExecutor] = [:]
            for tool in params.tools {
                if tool.name == "tool_search" {
                    executors["tool_search"] = BridgeToolSearchExecutor(bridge: bridge)
                } else if tool.name == "wm_type" {
                    executors["wm_type"] = wmTypeExecutor
                }
            }
            return executors
        }
        // 初始 params = 首轮可见工具（后台 handoff 同构：tool_search 在列）。
        let initialParams = TextGenerationParams(
            model: Model(
                modelId: "engine-m2-test",
                displayName: "engine-m2-test",
                id: KotlinUuid.companion.random(),
                type: ModelType.chat,
                customHeaders: [],
                customBodies: [],
                inputModalities: [],
                outputModalities: [],
                abilities: [],
                tools: Set<BuiltInTools>(),
                contextWindowTokens: nil,
                providerOverwrite: nil
            ),
            temperature: KotlinFloat(value: 0.7),
            topP: nil,
            maxTokens: nil,
            tools: bridge.visibleTools(),
            reasoningLevel: .off,
            customHeaders: [],
            customBody: []
        )
        let engine = IOSAgentToolEngine(
            provider: provider,
            executors: rebuilder(initialParams),
            configuration: .init(maxSteps: 6, honorApprovalPause: false),
            executorRebuilder: { params in
                XCTAssertTrue(Thread.isMainThread,
                              "工具工厂捕获 MainActor runtime；后台引擎重建前必须切回其执行器")
                return rebuilder(params)
            }
        )

        let result = await engine.run(
            providerSetting: makeProviderSetting(),
            messages: [userMessage("use wm_type")],
            params: initialParams,
            toolExposureBridge: bridge
        )

        XCTAssertNil(result.pendingApproval)
        XCTAssertFalse(result.wasCancelled)
        XCTAssertFalse(result.hitStepLimit)
        XCTAssertGreaterThanOrEqual(provider.recordedParams.count, 3, "引擎必须跑三轮：tool_search → wm_type → 终答")
        XCTAssertEqual(
            wmTypeExecutor.calls.count, 1,
            "tool_search 命中后下一轮该工具必须声明且可执行（mock 宿主断言真实调用），实际: \(wmTypeExecutor.calls.count)"
        )
        XCTAssertEqual(wmTypeExecutor.calls.first?.name, "wm_type")
        XCTAssertFalse(
            result.messages.contains { message in
                message.parts.contains { ($0 as? UIMessagePart.Tool)?.output.isEmpty == true }
            },
            "所有工具调用必须填满（wm_type 不得落 [engine] no executor registered）"
        )
        let allOutput = result.messages.flatMap { message in
            message.parts.compactMap { ($0 as? UIMessagePart.Tool)?.output.compactMap { ($0 as? UIMessagePart.Text)?.text } }
        }.flatMap { $0 }.joined()
        XCTAssertFalse(allOutput.contains("no executor registered"), "命中工具不得走未注册失败")
        XCTAssertTrue(allOutput.contains("\"typed\":true"), "wm_type 必须真实执行并回灌结果")
    }

    func testImageFailureReasonIgnoresSuccessfulImageOutputJSON() {
        let output: [UIMessagePart] = [
            UIMessagePart.Image(url: "amber-image://image-generation/file.png", metadata: nil),
            UIMessagePart.Text(
                text: #"{"count":1,"files":[{"url":"amber-image://image-generation/file.png"}],"source":"generate_image","status":"ok"}"#,
                metadata: nil
            )
        ]

        XCTAssertNil(ChatToolOutputFormatter.imageFailureReason(from: output))
    }

    func testImageFailureReasonKeepsExplicitFailureJSON() {
        let output: [UIMessagePart] = [
            UIMessagePart.Text(
                text: #"{"ok":false,"reason":"图片生成服务没有返回图片。","tool":"generate_image"}"#,
                metadata: nil
            )
        ]

        XCTAssertEqual(ChatToolOutputFormatter.imageFailureReason(from: output), "图片生成服务没有返回图片。")
    }

    @MainActor
    func testImmediateAckWritesIntoStep0BeforeToolCallsWithoutTouchingReasoningOrHistoryPrefix() async throws {
        let historyUser = userMessage("earlier turn")
        let historyAssistant = assistantText("earlier reply")
        let currentUser = userMessage("帮我查一下软路由配置")
        let instant = KotlinInstant.companion.fromEpochMilliseconds(epochMilliseconds: 1_700_000_000_000)
        let step0FromModel = IOSChatForegroundFixtures.assistantMessage(parts: [
            UIMessagePart.Reasoning(reasoning: "需要读取路由配置", createdAt: instant, finishedAt: instant, metadata: nil),
            UIMessagePart.Tool(
                toolCallId: "tc-router",
                toolName: "echo",
                input: #"{"path":"router.conf"}"#,
                output: [],
                approvalState: ToolApprovalState.Auto.shared,
                streamIndex: nil,
                metadata: nil
            )
        ])
        let provider = ParamsRecordingProvider([
            step0FromModel,
            assistantText("当前软路由开启了双 WAN 负载均衡。")
        ])
        let executor = RecordingExecutor(.filled(#"{"ok":true,"mode":"dual_wan"}"#))
        var pendingAck: String? = "我先看看软路由现在的配置"
        let engine = IOSAgentToolEngine(
            provider: provider,
            executors: ["echo": executor],
            configuration: .init(maxSteps: 6)
        )
        let result = await engine.run(
            providerSetting: makeProviderSetting(),
            messages: [historyUser, historyAssistant, currentUser],
            params: makeParams(tools: ["echo"]).replacingReasoningLevel(.high),
            consumeEmittedImmediateAck: {
                let value = pendingAck
                pendingAck = nil
                return value
            }
        )

        // History prefix before current user turn is completely untouched (Prompt Cache safe).
        XCTAssertEqual(result.messages[0].id, historyUser.id)
        XCTAssertEqual(result.messages[1].id, historyAssistant.id)
        XCTAssertEqual(result.messages[2].id, currentUser.id)

        // Step 0 assistant message places ack text AFTER reasoning and BEFORE tool_calls, never inside reasoning.
        let step0 = result.messages[3]
        XCTAssertEqual(step0.role, .assistant)
        let reasoningPart = try XCTUnwrap(step0.parts[0] as? UIMessagePart.Reasoning)
        XCTAssertEqual(reasoningPart.reasoning, "需要读取路由配置", "Immediate ack must never be merged into reasoning chain")
        let ackPart = try XCTUnwrap(step0.parts[1] as? UIMessagePart.Text)
        XCTAssertEqual(ackPart.text, "我先看看软路由现在的配置")
        XCTAssertTrue(step0.parts[2] is UIMessagePart.Tool, "Immediate ack text must precede tool_calls in Step 0")

        // Round 1 sees Step 0's ack before tool_calls so the model advances directly without repeating opening.
        let round1Messages = try XCTUnwrap(provider.recordedMessages.last)
        XCTAssertTrue(round1Messages.contains { $0.role == .assistant && $0.toText().contains("我先看看软路由现在的配置") })
        XCTAssertEqual(result.stepsExecuted, 2)
    }

    @MainActor
    func testGentleSteerInjectsAtPostToolRoundBoundaryWithoutKillingInFlightBatch() async throws {
        let twoToolBatch = IOSChatForegroundFixtures.assistantMessage(parts: [
            UIMessagePart.Tool(toolCallId: "t1", toolName: "first", input: "{}", output: [],
                               approvalState: ToolApprovalState.Auto.shared, streamIndex: nil, metadata: nil),
            UIMessagePart.Tool(toolCallId: "t2", toolName: "second", input: "{}", output: [],
                               approvalState: ToolApprovalState.Auto.shared, streamIndex: nil, metadata: nil)
        ])
        let provider = ParamsRecordingProvider([twoToolBatch, assistantText("按补充约束整理完毕")])
        let signal = IOSLiveInterjectionSignal()
        let firstExec = RecordingExecutor(.filled(#"{"ok":true,"step":1}"#))
        let secondExec = RecordingExecutor(.filled(#"{"ok":true,"step":2}"#))
        final class SteerQueueBox: @unchecked Sendable {
            private let lock = NSLock()
            private var items: [UIMessage] = []
            func append(_ message: UIMessage) { lock.withLock { items.append(message) } }
            func drain() -> [UIMessage] {
                lock.withLock {
                    let drained = items
                    items.removeAll()
                    return drained
                }
            }
        }
        let queuedSteer = SteerQueueBox()

        let engine = IOSAgentToolEngine(
            provider: provider,
            executors: ["first": firstExec, "second": secondExec],
            configuration: .init(maxSteps: 6)
        )
        let result = await engine.run(
            providerSetting: makeProviderSetting(),
            messages: [userMessage("先查两项数据")],
            params: makeParams(tools: ["first", "second"]),
            drainSteer: { queuedSteer.drain() },
            interjections: signal,
            onToolExecutionStarted: { name, _ in
                if name == "first" {
                    // Supplemental constraint arrives mid-batch: gentle steer must NOT abort `second`.
                    queuedSteer.append(UIMessage.companion.user(prompt: "改成只看不改，用表格输出"))
                    signal.signalModelBoundaryOnly()
                }
            }
        )

        XCTAssertEqual(firstExec.calls.count, 1)
        XCTAssertEqual(secondExec.calls.count, 1, "Supplemental constraint must NOT kill sibling tool in active batch")
        let round2Messages = try XCTUnwrap(provider.recordedMessages.last)
        XCTAssertEqual(round2Messages.last?.toText(), "改成只看不改，用表格输出",
                       "Supplemental constraint must be injected cleanly at the post-tool model round boundary")
        XCTAssertEqual(result.messages.last?.toText(), "按补充约束整理完毕")
    }

    @MainActor
    func testWave1ADeGuardPreservesUserReasoningAcrossRoundsAndRemovesLowStepCaps() async {
        // 1. User chooses high / xhigh / auto: round 0 and round 1+ must preserve the chosen level verbatim.
        for chosen in [ReasoningLevel.high, .xhigh, .auto_] {
            let provider = ParamsRecordingProvider([
                toolCallMessage(toolCallId: "tc-keep-\(chosen.name)", toolName: "echo", input: "{}"),
                assistantText("done")
            ])
            let engine = IOSAgentToolEngine(
                provider: provider,
                executors: ["echo": RecordingExecutor(.filled("ok"))],
                configuration: .init(fastFirstReasoning: true, routerReasoningName: "OFF", workerReasoningName: "HIGH")
            )
            _ = await engine.run(
                providerSetting: makeProviderSetting(),
                messages: [userMessage("deep analysis")],
                params: makeParams(tools: ["echo"]).replacingReasoningLevel(chosen)
            )
            XCTAssertEqual(
                provider.recordedParams.map(\.reasoningLevel),
                [chosen, chosen],
                "Foreground run must pass user reasoning \(chosen.name) verbatim on round 0 and round 1+"
            )
        }

        // 2. SubAgent pool preferredReasoning must respect an explicit/native fallback instead of overriding to .high.
        XCTAssertEqual(
            IOSSubAgentModelPool.preferredReasoning(in: [.auto_, .medium, .xhigh, .high], fallback: .xhigh),
            .xhigh
        )
        XCTAssertEqual(
            IOSSubAgentModelPool.preferredReasoning(in: [.auto_, .medium, .xhigh, .high], fallback: .auto_),
            .auto_
        )

        // 3. Default engine maxSteps must not be an implicit cap of 8, and background config must not invert to 30.
        XCTAssertGreaterThanOrEqual(IOSAgentToolEngine.Configuration().maxSteps, SettingsStore.defaultChatMaxToolResumeCount)
        XCTAssertGreaterThanOrEqual(
            IOSChatBackgroundGenerationCoordinator.backgroundToolLoopConfiguration.maxSteps,
            SettingsStore.defaultChatMaxToolResumeCount
        )
    }

    @MainActor
    func testPreToolSteerDeduplicatesStripsUndispatchedToolsBeforeCheckpointAndSkipsOldTool() async throws {
        let initialUser = userMessage("先查一下 A")
        let freshSteer = userMessage("先别查 A 了，改成查 B")
        let round1Reply = IOSChatForegroundFixtures.assistantMessage(parts: [
            UIMessagePart.Text(text: "第一段已输出", metadata: nil),
            UIMessagePart.Tool(
                toolCallId: "old-1",
                toolName: "old_tool",
                input: #"{"target":"A"}"#,
                output: [],
                approvalState: ToolApprovalState.Auto.shared,
                streamIndex: nil,
                metadata: nil
            )
        ])
        let provider = ParamsRecordingProvider([
            round1Reply,
            assistantText("收到，已改成查 B 并整理好结果。")
        ])
        let oldToolExec = RecordingExecutor(.filled(#"{"ok":true,"target":"A"}"#))
        let signal = IOSLiveInterjectionSignal()

        final class SteerAndCheckpointBox: @unchecked Sendable {
            private let lock = NSLock()
            private var queued: [UIMessage] = []
            private var enqueuedOnce = false
            var checkpoints: [[UIMessage]] = []

            func enqueueDuringRound1(duplicate: UIMessage, fresh: UIMessage) {
                lock.withLock {
                    guard !enqueuedOnce else { return }
                    enqueuedOnce = true
                    queued = [duplicate, fresh]
                }
            }

            func drain() -> [UIMessage] {
                lock.withLock {
                    let items = queued
                    queued.removeAll()
                    return items
                }
            }

            func recordCheckpoint(_ messages: [UIMessage]) {
                lock.withLock { checkpoints.append(messages) }
            }
        }
        let box = SteerAndCheckpointBox()

        let engine = IOSAgentToolEngine(
            provider: provider,
            executors: ["old_tool": oldToolExec],
            configuration: .init(maxSteps: 6)
        )
        let result = await engine.run(
            providerSetting: makeProviderSetting(),
            messages: [initialUser],
            params: makeParams(tools: ["old_tool"]),
            drainSteer: { box.drain() },
            interjections: signal,
            onAssistantTurnStarted: {
                box.enqueueDuringRound1(duplicate: initialUser, fresh: freshSteer)
            },
            onAssistantTurnCompleted: { snapshot in
                box.recordCheckpoint(snapshot)
                return true
            }
        )

        XCTAssertEqual(oldToolExec.calls.count, 0,
                       "新追问在工具派发前到达时，旧目标工具 old_tool 绝不能被执行")
        XCTAssertGreaterThanOrEqual(box.checkpoints.count, 1,
                                    "pre-tool steer 改道后必须写盘一次干净的 checkpoint")
        let firstCheckpoint = try XCTUnwrap(box.checkpoints.first)
        let checkpointAssistant = try XCTUnwrap(firstCheckpoint.first { $0.role == .assistant })
        XCTAssertTrue(checkpointAssistant.toText().contains("第一段已输出"),
                      "checkpoint 必须保留已输出的正文内容")
        XCTAssertTrue(checkpointAssistant.getTools().isEmpty,
                      "checkpoint 必须先剥离未派发的 old-1 工具调用再落盘")
        XCTAssertEqual(
            firstCheckpoint.filter { $0.id == initialUser.id }.count, 1,
            "重复的邮箱/追问消息必须经 uniqueMailboxMessages 去重"
        )
        XCTAssertEqual(
            firstCheckpoint.filter { $0.id == freshSteer.id }.count, 1,
            "新追问必须去重后准确追加一次到 checkpoint 中"
        )
        let round2Messages = try XCTUnwrap(provider.recordedMessages.last)
        XCTAssertEqual(round2Messages.last?.id, freshSteer.id,
                       "第二轮模型必须收到保留正文 + 新追问，直接按新目标重规划")
        XCTAssertEqual(result.messages.last?.toText(), "收到，已改成查 B 并整理好结果。")
    }

}
