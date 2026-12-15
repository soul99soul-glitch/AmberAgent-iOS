import XCTest
@preconcurrency import Shared
@testable import iosApp

/// SubAgent engine-runner tests. These verify the multi-turn loop, parent-tool
/// injection, and `subagent_report` capture MECHANICS with a scripted provider
/// (no real model). Real multi-turn behavior + tool execution quality is
/// validated via manual smoke with a real API key.
@MainActor
final class IOSSubAgentEngineRunnerTests: XCTestCase {

    func testLiveModelFinishFlushesLatestCoalescedText() {
        let model = SubAgentLiveModel()
        model.ingest("first")
        model.ingest("latest")

        model.finish()

        XCTAssertEqual(model.text, "latest")
        XCTAssertFalse(model.isRunning)
    }

    func testBrowserDefaultToolsIncludeOnlyEnabledBrowserMcpToolsInAvailableSet() {
        let enabledServer = IOSMcpServerConfig.streamableHTTP(
            name: "moli",
            url: "https://moli.example.test/mcp",
            enabled: true,
            tools: [
                IOSMcpTool(name: "browser_snapshot", description: "snapshot", enabled: true),
                IOSMcpTool(name: "browser_click", description: "click", enabled: false),
                IOSMcpTool(name: "search", description: "ordinary", enabled: true)
            ]
        )
        let disabledServer = IOSMcpServerConfig.streamableHTTP(
            name: "off",
            url: "https://off.example.test/mcp",
            enabled: false,
            tools: [IOSMcpTool(name: "browser_snapshot", description: "snapshot", enabled: true)]
        )
        let available = [
            "wm_state",
            ToolKt.expandedMcpToolName(server: "moli", tool: "browser_snapshot"),
            ToolKt.expandedMcpToolName(server: "moli", tool: "browser_click"),
            ToolKt.expandedMcpToolName(server: "off", tool: "browser_snapshot"),
            ToolKt.expandedMcpToolName(server: "moli", tool: "search")
        ]

        let names = IOSSubAgentRoleCatalog.defaultToolNames(
            roleId: "browser",
            availableToolNames: available,
            mcpServers: [enabledServer, disabledServer]
        )

        XCTAssertTrue(names.contains("wm_state"))
        XCTAssertTrue(names.contains(ToolKt.expandedMcpToolName(server: "moli", tool: "browser_snapshot")))
        XCTAssertFalse(names.contains(ToolKt.expandedMcpToolName(server: "moli", tool: "browser_click")))
        XCTAssertFalse(names.contains(ToolKt.expandedMcpToolName(server: "off", tool: "browser_snapshot")))
        XCTAssertFalse(names.contains(ToolKt.expandedMcpToolName(server: "moli", tool: "search")))
    }

    private func makeProviderSetting() -> ProviderSetting.OpenAI {
        ProviderSetting.OpenAI(
            id: KotlinUuid.companion.random(),
            enabled: true,
            name: "subagent-test",
            models: [],
            balanceOption: BalanceOption(enabled: false, apiPath: "", resultPath: ""),
            builtIn: false,
            descriptionText: nil,
            shortDescriptionText: nil,
            apiKey: "sk-test",
            baseUrl: "https://example.test",
            chatCompletionsPath: "/chat/completions",
            useResponseApi: false,
            authMode: OpenAIAuthMode.apiKey,
            brand: OpenAIBrand.generic
        )
    }

    /// A scripted provider that returns a queue of assistant turns. The engine
    /// drives the SubAgent loop; this lets us assert the report was captured and
    /// parent tools were invoked WITHOUT a real model.
    final class ScriptedProvider: IOSAgentTextProvider, @unchecked Sendable {
        private var script: [UIMessage]
        private(set) var callCount = 0
        private(set) var seenToolNames: [String] = []
        private(set) var seenModelId: String?
        private(set) var seenTemperature: Float?
        private(set) var seenMaxTokens: Int32?
        private(set) var seenCustomHeaderNames: [String] = []
        private(set) var seenMessages: [UIMessage] = []
        init(_ script: [UIMessage]) { self.script = script }

        func generateText(
            providerSetting: ProviderSetting,
            messages: [UIMessage],
            params: TextGenerationParams
        ) async throws -> MessageChunk {
            callCount += 1
            seenToolNames = params.tools.map(\.name)
            seenModelId = params.model.modelId
            seenTemperature = params.temperature.map { Float(truncating: $0) }
            seenMaxTokens = params.maxTokens.map { Int32(truncating: $0) }
            seenCustomHeaderNames = params.customHeaders.map(\.name)
            seenMessages = messages
            if !script.isEmpty {
                let msg = script.removeFirst()
                return chunk(with: msg)
            }
            return chunk(with: UIMessage(
                id: KotlinUuid.companion.random(),
                role: MessageRole.assistant,
                parts: [UIMessagePart.Text(text: "done", metadata: nil)],
                annotations: [],
                createdAt: Kotlinx_datetimeLocalDateTime(year: 2026, month: 6, day: 20, hour: 0, minute: 0, second: 0, nanosecond: 0),
                finishedAt: nil,
                modelId: nil,
                usage: nil,
                translation: nil
            ))
        }

        private func chunk(with message: UIMessage) -> MessageChunk {
            MessageChunk(
                id: "chunk-\(UUID().uuidString)",
                model: "test",
                choices: [UIMessageChoice(index: 0, delta: nil, message: message, finishReason: "stop")],
                usage: nil
            )
        }
    }

    final class FailingProvider: IOSAgentTextProvider, @unchecked Sendable {
        func generateText(
            providerSetting: ProviderSetting,
            messages: [UIMessage],
            params: TextGenerationParams
        ) async throws -> MessageChunk {
            throw NSError(
                domain: "IOSSubAgentEngineRunnerTests",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "provider unavailable"]
            )
        }
    }

    final class SuspendedProvider: IOSAgentTextProvider, @unchecked Sendable {
        func generateText(
            providerSetting: ProviderSetting,
            messages: [UIMessage],
            params: TextGenerationParams
        ) async throws -> MessageChunk {
            try await Task.sleep(nanoseconds: 5_000_000_000)
            throw CancellationError()
        }
    }

    private func makeMessage(role: MessageRole, parts: [UIMessagePart]) -> UIMessage {
        let now = Kotlinx_datetimeLocalDateTime(year: 2026, month: 6, day: 20, hour: 0, minute: 0, second: 0, nanosecond: 0)
        return UIMessage(
            id: KotlinUuid.companion.random(),
            role: role,
            parts: parts,
            annotations: [],
            createdAt: now,
            finishedAt: nil,
            modelId: nil,
            usage: nil,
            translation: nil
        )
    }

    /// Scripted engine runner: injects a scripted provider + a recording parent
    /// tool executor so we can assert the loop ran and the report was captured.
    /// This bypasses the real OpenAIKmpProviderAdapter in runViaEngine by
    /// re-implementing the loop with the same executors the runner builds.
    func testReportIsCapturedWhenModelCallsSubagentReport() async {
        // Script: [assistant calls subagent_report, then final text].
        let reportCall = makeMessage(
            role: MessageRole.assistant,
            parts: [UIMessagePart.Tool(
                toolCallId: "rep-1",
                toolName: "subagent_report",
                input: "{\"summary\":\"found 3 sources\",\"findings\":[\"a\",\"b\"]}",
                output: [],
                approvalState: ToolApprovalState.Auto.shared,
                streamIndex: nil,
                metadata: nil
            )]
        )
        let finalText = makeMessage(role: MessageRole.assistant, parts: [UIMessagePart.Text(text: "Done.", metadata: nil)])
        let provider = ScriptedProvider([reportCall, finalText])

        let reportCapture = SubAgentReportCaptureExecutor()
        let engine = IOSAgentToolEngine(
            provider: provider,
            executors: ["subagent_report": reportCapture],
            configuration: .init(maxSteps: 5, honorApprovalPause: false)
        )
        let params = TextGenerationParams(
            model: Model(modelId: "test", displayName: "test", id: KotlinUuid.companion.random(), type: ModelType.chat, customHeaders: [], customBodies: [], inputModalities: [], outputModalities: [], abilities: [], tools: Set<BuiltInTools>(), contextWindowTokens: nil, providerOverwrite: nil),
            temperature: KotlinFloat(value: 0.7),
            topP: nil,
            maxTokens: nil,
            tools: [],
            reasoningLevel: .off,
            customHeaders: [],
            customBody: []
        )
        let result = await engine.run(
            providerSetting: makeProviderSetting(),
            messages: [makeMessage(role: MessageRole.user, parts: [UIMessagePart.Text(text: "find sources", metadata: nil)])],
            params: params
        )

        XCTAssertNotNil(reportCapture.captured, "report must be captured when the model calls subagent_report")
        XCTAssertTrue(reportCapture.captured?.contains("found 3 sources") ?? false)
        XCTAssertFalse(result.hitStepLimit)
    }

    /// Parent tools in the registry must be executable by the engine (the
    /// SubAgent runner passes the role's allowed tools as executors).
    func testParentToolExecutorIsInvokedWhenCalled() async {
        final class RecordingExecutor: IOSToolExecutor {
            private(set) var calls: [(name: String, args: String)] = []
            func execute(name: String, arguments: String, isUserInitiated: Bool) async -> IOSAgentToolOutcome {
                calls.append((name, arguments))
                return .filled("{\"results\":[]}")
            }
        }
        let parentExecutor = RecordingExecutor()
        let searchCall = makeMessage(
            role: MessageRole.assistant,
            parts: [UIMessagePart.Tool(toolCallId: "s-1", toolName: "search_web", input: "{\"query\":\"x\"}", output: [], approvalState: ToolApprovalState.Auto.shared, streamIndex: nil, metadata: nil)]
        )
        let finalText = makeMessage(role: MessageRole.assistant, parts: [UIMessagePart.Text(text: "Done.", metadata: nil)])
        let provider = ScriptedProvider([searchCall, finalText])

        let engine = IOSAgentToolEngine(
            provider: provider,
            executors: ["search_web": parentExecutor],
            configuration: .init(maxSteps: 5)
        )
        let params = TextGenerationParams(
            model: Model(modelId: "test", displayName: "test", id: KotlinUuid.companion.random(), type: ModelType.chat, customHeaders: [], customBodies: [], inputModalities: [], outputModalities: [], abilities: [], tools: Set<BuiltInTools>(), contextWindowTokens: nil, providerOverwrite: nil),
            temperature: KotlinFloat(value: 0.7), topP: nil, maxTokens: nil, tools: [], reasoningLevel: .off, customHeaders: [], customBody: []
        )
        _ = await engine.run(
            providerSetting: makeProviderSetting(),
            messages: [makeMessage(role: MessageRole.user, parts: [UIMessagePart.Text(text: "search", metadata: nil)])],
            params: params
        )

        XCTAssertEqual(parentExecutor.calls.count, 1)
        XCTAssertEqual(parentExecutor.calls.first?.name, "search_web")
    }

    /// The background coordinator's real engine configuration must leave room
    /// for a child-agent chain longer than the old six-round cap. Unique inputs
    /// keep the loop guard out of this budget test so only maxSteps is covered.
    func testBackgroundToolLoopBudgetCompletesMoreThanSixToolRounds() async {
        final class LoopingExecutor: IOSToolExecutor {
            private(set) var calls = 0

            func execute(name: String, arguments: String, isUserInitiated: Bool) async -> IOSAgentToolOutcome {
                calls += 1
                return .filled("{\"ok\":true}")
            }
        }

        let toolTurns = (1...7).map { round in
            makeMessage(
                role: MessageRole.assistant,
                parts: [UIMessagePart.Tool(
                    toolCallId: "background-\(round)",
                    toolName: "background_probe",
                    input: "{\"round\":\(round)}",
                    output: [],
                    approvalState: ToolApprovalState.Auto.shared,
                    streamIndex: nil,
                    metadata: nil
                )]
            )
        }
        let provider = ScriptedProvider(
            toolTurns + [makeMessage(role: MessageRole.assistant, parts: [UIMessagePart.Text(text: "Done.", metadata: nil)])]
        )
        let executor = LoopingExecutor()
        let engine = IOSAgentToolEngine(
            provider: provider,
            executors: ["background_probe": executor],
            configuration: IOSChatBackgroundGenerationCoordinator.backgroundToolLoopConfiguration
        )
        let model = Model(
            modelId: "test",
            displayName: "test",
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
            temperature: KotlinFloat(value: 0.7),
            topP: nil,
            maxTokens: nil,
            tools: [],
            reasoningLevel: .off,
            customHeaders: [],
            customBody: []
        )

        let result = await engine.run(
            providerSetting: makeProviderSetting(),
            messages: [makeMessage(role: MessageRole.user, parts: [UIMessagePart.Text(text: "run", metadata: nil)])],
            params: params
        )

        XCTAssertEqual(executor.calls, 7)
        XCTAssertEqual(result.stepsExecuted, 8)
        XCTAssertFalse(result.hitStepLimit)
    }

    /// When the model never calls subagent_report, the capture executor stays
    /// nil — the runner falls back to visible text (tested at the engine level
    /// by asserting captured is nil after a plain-text-only run).
    func testNoReportCapturedWhenModelSkipsIt() async {
        let reportCapture = SubAgentReportCaptureExecutor()
        let provider = ScriptedProvider([
            makeMessage(role: MessageRole.assistant, parts: [UIMessagePart.Text(text: "just text, no report", metadata: nil)])
        ])
        let engine = IOSAgentToolEngine(
            provider: provider,
            executors: ["subagent_report": reportCapture],
            configuration: .init(maxSteps: 3)
        )
        let params = TextGenerationParams(
            model: Model(modelId: "test", displayName: "test", id: KotlinUuid.companion.random(), type: ModelType.chat, customHeaders: [], customBodies: [], inputModalities: [], outputModalities: [], abilities: [], tools: Set<BuiltInTools>(), contextWindowTokens: nil, providerOverwrite: nil),
            temperature: KotlinFloat(value: 0.7), topP: nil, maxTokens: nil, tools: [], reasoningLevel: .off, customHeaders: [], customBody: []
        )
        _ = await engine.run(
            providerSetting: makeProviderSetting(),
            messages: [makeMessage(role: MessageRole.user, parts: [UIMessagePart.Text(text: "go", metadata: nil)])],
            params: params
        )
        XCTAssertNil(reportCapture.captured)
    }

    func testRunViaEngineDeclaresReportToolsListAndAllowlistTools() async {
        let toolsListCall = makeMessage(
            role: MessageRole.assistant,
            parts: [UIMessagePart.Tool(
                toolCallId: "tools-1",
                toolName: "tools_list",
                input: "{}",
                output: [],
                approvalState: ToolApprovalState.Auto.shared,
                streamIndex: nil,
                metadata: nil
            )]
        )
        let reportCall = makeMessage(
            role: MessageRole.assistant,
            parts: [UIMessagePart.Tool(
                toolCallId: "rep-1",
                toolName: "subagent_report",
                input: "{\"summary\":\"tools listed\"}",
                output: [],
                approvalState: ToolApprovalState.Auto.shared,
                streamIndex: nil,
                metadata: nil
            )]
        )
        let finalText = makeMessage(role: MessageRole.assistant, parts: [UIMessagePart.Text(text: "Done.", metadata: nil)])
        let provider = ScriptedProvider([toolsListCall, reportCall, finalText])
        let runner = SubAgentRunner(taskStore: IOSAdvancedTaskStore(userDefaults: UserDefaults(suiteName: "subagent-\(UUID().uuidString)")!, storageKey: "tasks"))

        let result = await runner.runViaEngine(
            objective: "List tools and report",
            roleId: "explorer",
            requestedToolScope: ["search_web"],
            providerSetting: makeProviderSetting(),
            modelId: "test-model",
            parentToolExecutors: [:],
            provider: provider
        )

        let declared = Set(provider.seenToolNames)
        XCTAssertTrue(declared.contains("subagent_report"))
        XCTAssertTrue(declared.contains("tools_list"))
        XCTAssertTrue(declared.contains("search_web"))
        XCTAssertTrue(result.contains("\"report_captured\":true"))
        XCTAssertGreaterThanOrEqual(provider.callCount, 2)
    }

    func testRunViaEngineDeniesRequestedWriteOrSensitiveToolsBeforeModelCall() async {
        let provider = ScriptedProvider([])
        let runner = SubAgentRunner(taskStore: IOSAdvancedTaskStore(userDefaults: UserDefaults(suiteName: "subagent-denied-\(UUID().uuidString)")!, storageKey: "tasks"))

        let result = await runner.runViaEngine(
            objective: "Write a file",
            roleId: "explorer",
            requestedToolScope: ["workspace_file_write", "wm_click"],
            providerSetting: makeProviderSetting(),
            modelId: "test-model",
            parentToolExecutors: [:],
            provider: provider
        )

        XCTAssertEqual(provider.callCount, 0)
        XCTAssertTrue(result.contains("\"denied\":true"))
        XCTAssertTrue(result.contains("workspace_file_write"))
        XCTAssertTrue(result.contains("wm_click"))
    }

    func testRunViaEngineInheritsParentGenerationParams() async {
        let reportCall = makeMessage(
            role: MessageRole.assistant,
            parts: [UIMessagePart.Tool(
                toolCallId: "rep-params",
                toolName: "subagent_report",
                input: "{\"summary\":\"params inherited\"}",
                output: [],
                approvalState: ToolApprovalState.Auto.shared,
                streamIndex: nil,
                metadata: nil
            )]
        )
        let provider = ScriptedProvider([reportCall])
        let runner = SubAgentRunner(taskStore: IOSAdvancedTaskStore(userDefaults: UserDefaults(suiteName: "subagent-params-\(UUID().uuidString)")!, storageKey: "tasks"))
        let baseParams = TextGenerationParams(
            model: Model(
                modelId: "parent-model",
                displayName: "Parent Model",
                id: KotlinUuid.companion.random(),
                type: ModelType.chat,
                customHeaders: [CustomHeader(name: "X-Parent", value: "1")],
                customBodies: [],
                inputModalities: [],
                outputModalities: [],
                abilities: [],
                tools: Set<BuiltInTools>(),
                contextWindowTokens: nil,
                providerOverwrite: nil
            ),
            temperature: KotlinFloat(value: 0.25),
            topP: nil,
            maxTokens: KotlinInt(value: 321),
            tools: [],
            reasoningLevel: .off,
            customHeaders: [CustomHeader(name: "X-Parent", value: "1")],
            customBody: []
        )

        _ = await runner.runViaEngine(
            objective: "Check inherited params",
            roleId: "explorer",
            requestedToolScope: [],
            providerSetting: makeProviderSetting(),
            modelId: "fallback-model",
            baseParams: baseParams,
            parentToolExecutors: [:],
            provider: provider
        )

        XCTAssertEqual(provider.seenModelId, "parent-model")
        XCTAssertEqual(Double(provider.seenTemperature ?? -1), 0.25, accuracy: 0.001)
        XCTAssertEqual(provider.seenMaxTokens, 321)
        XCTAssertTrue(provider.seenCustomHeaderNames.contains("X-Parent"))
        XCTAssertTrue(provider.seenToolNames.contains("subagent_report"))
    }

    func testRunViaEngineDoesNotTurnReportBudgetIntoPerTurnTokenLimit() async {
        let provider = ScriptedProvider([
            makeMessage(role: MessageRole.assistant, parts: [UIMessagePart.Text(text: "Done.", metadata: nil)])
        ])
        let runner = SubAgentRunner(taskStore: IOSAdvancedTaskStore(
            userDefaults: UserDefaults(suiteName: "subagent-budget-cap-\(UUID().uuidString)")!,
            storageKey: "tasks"
        ))
        let model = Model(
            modelId: "parent-model",
            displayName: "Parent Model",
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
        let baseParams = TextGenerationParams(
            model: model,
            temperature: nil,
            topP: nil,
            maxTokens: KotlinInt(value: 16_000),
            tools: [],
            reasoningLevel: .off,
            customHeaders: [],
            customBody: []
        )

        _ = await runner.runViaEngine(
            objective: "Respect the requested output budget",
            outputBudgetCharsOverride: 4_000,
            providerSetting: makeProviderSetting(),
            modelId: "fallback-model",
            baseParams: baseParams,
            parentToolExecutors: [:],
            provider: provider
        )

        XCTAssertEqual(provider.seenMaxTokens, 16_000)
    }

    func testRunViaEngineUsesSavedRolePromptOverride() async {
        let provider = ScriptedProvider([
            makeMessage(role: MessageRole.assistant, parts: [UIMessagePart.Text(text: "Done.", metadata: nil)])
        ])
        let runner = SubAgentRunner(taskStore: IOSAdvancedTaskStore(
            userDefaults: UserDefaults(suiteName: "subagent-role-task-\(UUID().uuidString)")!,
            storageKey: "tasks"
        ))

        _ = await runner.runViaEngine(
            objective: "Use the saved role",
            roleId: "explorer",
            savedRolePromptOverride: "SAVED_ROLE_OVERRIDE_SENTINEL",
            providerSetting: makeProviderSetting(),
            modelId: "override-model",
            parentToolExecutors: [:],
            provider: provider
        )

        let systemText = provider.seenMessages
            .filter { $0.role == MessageRole.system }
            .map { $0.toText() }
            .joined(separator: "\n")
        XCTAssertTrue(systemText.contains("SAVED_ROLE_OVERRIDE_SENTINEL"), systemText)
    }

    func testRunViaEngineIncludesProvidedSkillContextInSystemPrompt() async {
        let provider = ScriptedProvider([
            makeMessage(role: MessageRole.assistant, parts: [UIMessagePart.Text(text: "Done.", metadata: nil)])
        ])
        let runner = SubAgentRunner(taskStore: IOSAdvancedTaskStore(
            userDefaults: UserDefaults(suiteName: "subagent-skill-task-\(UUID().uuidString)")!,
            storageKey: "tasks"
        ))

        _ = await runner.runViaEngine(
            objective: "Use the configured skill",
            roleId: "explorer",
            skillContext: "SKILL_CONTEXT_SENTINEL",
            providerSetting: makeProviderSetting(),
            modelId: "skill-model",
            parentToolExecutors: [:],
            provider: provider
        )

        let systemText = provider.seenMessages
            .filter { $0.role == MessageRole.system }
            .map { $0.toText() }
            .joined(separator: "\n")
        XCTAssertTrue(systemText.contains("SKILL_CONTEXT_SENTINEL"), systemText)
    }

    func testRunViaEnginePersistsProviderFailureInsteadOfCompletion() async throws {
        let store = IOSAdvancedTaskStore(
            userDefaults: UserDefaults(suiteName: "subagent-provider-failure-\(UUID().uuidString)")!,
            storageKey: "tasks"
        )
        let runner = SubAgentRunner(taskStore: store)

        let output = await runner.runViaEngine(
            objective: "Fail honestly",
            providerSetting: makeProviderSetting(),
            modelId: "test-model",
            parentToolExecutors: [:],
            provider: FailingProvider()
        )

        let task = try XCTUnwrap(store.recent(kind: .subAgent, limit: 1).first)
        XCTAssertEqual(task.status, .failed)
        XCTAssertEqual(task.error, "provider unavailable")
        XCTAssertTrue(output.contains("\"ok\":false"))
    }

    func testRunViaEnginePersistsCallerCancellationInsteadOfCompletion() async throws {
        let store = IOSAdvancedTaskStore(
            userDefaults: UserDefaults(suiteName: "subagent-cancelled-\(UUID().uuidString)")!,
            storageKey: "tasks"
        )
        let runner = SubAgentRunner(taskStore: store)
        let run = Task {
            await runner.runViaEngine(
                objective: "Cancel honestly",
                providerSetting: makeProviderSetting(),
                modelId: "test-model",
                parentToolExecutors: [:],
                provider: SuspendedProvider()
            )
        }

        await Task.yield()
        run.cancel()
        let output = await run.value

        let task = try XCTUnwrap(store.recent(kind: .subAgent, limit: 1).first)
        XCTAssertEqual(task.status, .cancelled)
        XCTAssertTrue(output.contains("\"status\":\"cancelled\""))
    }

    func testCancelCurrentRunCancelsStandaloneEngineTask() async throws {
        let store = IOSAdvancedTaskStore(
            userDefaults: UserDefaults(suiteName: "subagent-ui-cancelled-\(UUID().uuidString)")!,
            storageKey: "tasks"
        )
        let runner = SubAgentRunner(taskStore: store)
        let run = Task {
            await runner.runViaEngine(
                objective: "Cancel from the standalone UI",
                providerSetting: makeProviderSetting(),
                modelId: "test-model",
                parentToolExecutors: [:],
                provider: SuspendedProvider()
            )
        }

        for _ in 0..<100 where !runner.hasActiveEngineRunForTesting {
            await Task.yield()
        }
        XCTAssertTrue(runner.hasActiveEngineRunForTesting)
        runner.cancelCurrentRun()
        let output = await run.value

        let task = try XCTUnwrap(store.recent(kind: .subAgent, limit: 1).first)
        XCTAssertEqual(task.status, .cancelled)
        XCTAssertTrue(output.contains("\"status\":\"cancelled\""), output)
        XCTAssertFalse(runner.hasActiveEngineRunForTesting)
    }

    func testRunViaEngineEnforcesRoleTimeoutInsteadOfReportingCompletion() async throws {
        let store = IOSAdvancedTaskStore(
            userDefaults: UserDefaults(suiteName: "subagent-timeout-\(UUID().uuidString)")!,
            storageKey: "tasks"
        )
        let runner = SubAgentRunner(taskStore: store)

        let output = await runner.runViaEngine(
            objective: "Timeout honestly",
            providerSetting: makeProviderSetting(),
            modelId: "test-model",
            parentToolExecutors: [:],
            timeoutSeconds: 0.01,
            provider: SuspendedProvider()
        )

        let task = try XCTUnwrap(store.recent(kind: .subAgent, limit: 1).first)
        XCTAssertEqual(task.status, .timedOut)
        XCTAssertTrue(output.contains("\"status\":\"timed_out\""))
    }

    // MARK: - G3: unknown role ids, custom roles, budgets, tool_scope

    func testRunViaEngineUnknownRoleIdReturnsStructuredErrorInsteadOfFallingBack() async {
        let provider = ScriptedProvider([])
        let runner = SubAgentRunner(taskStore: IOSAdvancedTaskStore(
            userDefaults: UserDefaults(suiteName: "subagent-unknown-role-\(UUID().uuidString)")!,
            storageKey: "tasks"
        ))

        let result = await runner.runViaEngine(
            objective: "Anything",
            roleId: "nobody",
            providerSetting: makeProviderSetting(),
            modelId: "test-model",
            parentToolExecutors: [:],
            provider: provider
        )

        XCTAssertEqual(provider.callCount, 0, "no model call when the role cannot be resolved")
        XCTAssertTrue(result.contains("\"ok\":false"), result)
        XCTAssertTrue(result.contains("Unknown sub-agent role_id"), result)
        XCTAssertTrue(result.contains("explorer"), result)
        XCTAssertTrue(result.contains("fixer"), result)
        XCTAssertFalse(result.contains("\"role_name\""), "must not silently fall back to explorer")
    }

    func testRunViaEngineCustomRoleAppliesPromptAndClampsBudgets() async {
        let reportCall = makeMessage(
            role: MessageRole.assistant,
            parts: [UIMessagePart.Tool(
                toolCallId: "rep-custom",
                toolName: "subagent_report",
                input: "{\"summary\":\"custom role ran\"}",
                output: [],
                approvalState: ToolApprovalState.Auto.shared,
                streamIndex: nil,
                metadata: nil
            )]
        )
        let finalText = makeMessage(role: MessageRole.assistant, parts: [UIMessagePart.Text(text: "Done.", metadata: nil)])
        let provider = ScriptedProvider([reportCall, finalText])
        let runner = SubAgentRunner(taskStore: IOSAdvancedTaskStore(
            userDefaults: UserDefaults(suiteName: "subagent-custom-\(UUID().uuidString)")!,
            storageKey: "tasks"
        ))

        let result = await runner.runViaEngine(
            objective: "Review animation polish",
            roleId: "explorer",
            requestedToolScope: [],
            customRoleName: "Animation Reviewer",
            customRoleLens: "SwiftUI 动画细节评审",
            customRolePrompt: "你是一名 SwiftUI 动画评审，专注 120Hz 时序与手感。",
            maxTurnsOverride: 99,
            outputBudgetCharsOverride: 999_999,
            providerSetting: makeProviderSetting(),
            modelId: "test-model",
            parentToolExecutors: [:],
            provider: provider
        )

        let systemText = provider.seenMessages
            .filter { $0.role == MessageRole.system }
            .map { $0.toText() }
            .joined(separator: "\n")
        XCTAssertTrue(systemText.contains("你是一名 SwiftUI 动画评审"), systemText)
        XCTAssertTrue(systemText.contains("Animation Reviewer"), systemText)
        // Custom role identity + clamped budgets surface in the result.
        XCTAssertTrue(result.contains("\"role_id\":\"custom\""), result)
        XCTAssertTrue(result.contains("\"role_name\":\"Animation Reviewer\""), result)
        // max_turns 99 -> clamped to 32 (Q4: default 16, upper 32); output budget
        // clamped to IOSSubAgentRoleCatalog.maxOutputBudgetChars.
        XCTAssertEqual(IOSSubAgentRoleCatalog.defaultMaxTurns, 16)
        XCTAssertEqual(IOSSubAgentRoleCatalog.maxTurnsUpperBound, 32)
        XCTAssertTrue(runner.lastTask?.budgetSummary.contains("turns 32") == true)
        XCTAssertNil(provider.seenMaxTokens)
    }

    func testRunViaEngineBubblesApprovalToParentAndResumesOnApproveAndDeny() async throws {
        final class ApprovalGatedSearchExecutor: IOSToolExecutor {
            var directCalls = 0
            func execute(name: String, arguments: String, isUserInitiated: Bool) async -> IOSAgentToolOutcome {
                directCalls += 1
                if isUserInitiated {
                    return .filled(#"{"ok":true,"results":["approved-hit"]}"#)
                }
                return .needsApproval("需要父会话确认 search_web")
            }
        }

        // 1. Approved path: sub-agent pauses, bubbles approval to parent, executes tool, and finishes cleanly.
        let searchCall = makeMessage(
            role: MessageRole.assistant,
            parts: [UIMessagePart.Tool(
                toolCallId: "sub-call-1",
                toolName: "search_web",
                input: #"{"query":"amber"}"#,
                output: [],
                approvalState: ToolApprovalState.Auto.shared,
                streamIndex: nil,
                metadata: nil
            )]
        )
        let reportCall = makeMessage(
            role: MessageRole.assistant,
            parts: [UIMessagePart.Tool(
                toolCallId: "sub-report-1",
                toolName: "subagent_report",
                input: #"{"summary":"approved search completed"}"#,
                output: [],
                approvalState: ToolApprovalState.Auto.shared,
                streamIndex: nil,
                metadata: nil
            )]
        )
        let doneText = makeMessage(role: MessageRole.assistant, parts: [UIMessagePart.Text(text: "Done.", metadata: nil)])
        let approveProvider = ScriptedProvider([searchCall, reportCall, doneText])
        let gatedExecutor = ApprovalGatedSearchExecutor()
        var promptedTools: [String] = []
        let runner = SubAgentRunner(taskStore: IOSAdvancedTaskStore(
            userDefaults: UserDefaults(suiteName: "subagent-approval-\(UUID().uuidString)")!,
            storageKey: "tasks"
        ))

        let approveResult = await runner.runViaEngine(
            objective: "Search with parent approval",
            roleId: "explorer",
            requestedToolScope: ["search_web"],
            providerSetting: makeProviderSetting(),
            modelId: "test-model",
            parentToolExecutors: ["search_web": gatedExecutor],
            sourceConversationId: "parent-conv-1",
            provider: approveProvider,
            approvalHandler: { pending in
                promptedTools.append(pending.toolName)
                return true
            }
        )
        XCTAssertEqual(promptedTools, ["search_web"])
        XCTAssertTrue(approveResult.contains("\"ok\":true"), approveResult)
        XCTAssertTrue(approveResult.contains("approved search completed"), approveResult)
        XCTAssertEqual(gatedExecutor.directCalls, 2)

        // 2. Denied path: sub-agent receives structured denial and resumes to conclude honestly.
        let denyProvider = ScriptedProvider([
            searchCall,
            makeMessage(role: MessageRole.assistant, parts: [UIMessagePart.Text(text: "搜索未获父会话批准，已停止检索。", metadata: nil)])
        ])
        let denyExecutor = ApprovalGatedSearchExecutor()
        let denyResult = await runner.runViaEngine(
            objective: "Search denied by parent",
            roleId: "explorer",
            requestedToolScope: ["search_web"],
            providerSetting: makeProviderSetting(),
            modelId: "test-model",
            parentToolExecutors: ["search_web": denyExecutor],
            sourceConversationId: "parent-conv-1",
            provider: denyProvider,
            approvalHandler: { _ in false }
        )
        XCTAssertTrue(denyResult.contains("\"ok\":true"), denyResult)
        XCTAssertTrue(denyResult.contains("搜索未获父会话批准"), denyResult)
        XCTAssertEqual(denyExecutor.directCalls, 1)
    }

    func testRunViaEngineCustomRoleClampsLowBudgetsUpToDefaults() async {
        let finalText = makeMessage(role: MessageRole.assistant, parts: [UIMessagePart.Text(text: "Done.", metadata: nil)])
        let provider = ScriptedProvider([finalText])
        let runner = SubAgentRunner(taskStore: IOSAdvancedTaskStore(
            userDefaults: UserDefaults(suiteName: "subagent-custom-low-\(UUID().uuidString)")!,
            storageKey: "tasks"
        ))

        _ = await runner.runViaEngine(
            objective: "Tiny custom run",
            customRolePrompt: "做一件小事。",
            maxTurnsOverride: 1,
            outputBudgetCharsOverride: 100,
            providerSetting: makeProviderSetting(),
            modelId: "test-model",
            parentToolExecutors: [:],
            provider: provider
        )

        // max_turns 1 -> clamped to 2; output budget 100 -> clamped to 4000
        // chars, without imposing an unrelated provider output limit.
        XCTAssertNil(provider.seenMaxTokens)
    }

    func testRunViaEngineCustomRoleStillDeniedForWriteTools() async {
        let provider = ScriptedProvider([])
        let runner = SubAgentRunner(taskStore: IOSAdvancedTaskStore(
            userDefaults: UserDefaults(suiteName: "subagent-custom-denied-\(UUID().uuidString)")!,
            storageKey: "tasks"
        ))

        let result = await runner.runViaEngine(
            objective: "Write a file",
            requestedToolScope: ["search_web", "workspace_file_write"],
            customRolePrompt: "你是一个写文件专家。",
            providerSetting: makeProviderSetting(),
            modelId: "test-model",
            parentToolExecutors: [:],
            provider: provider
        )

        XCTAssertEqual(provider.callCount, 0)
        XCTAssertTrue(result.contains("\"denied\":true"), result)
        XCTAssertTrue(result.contains("workspace_file_write"), result)
    }

    func testRunViaEngineToolScopeNarrowsWithinAllowlistAndReportsRemovedTools() async {
        let reportCall = makeMessage(
            role: MessageRole.assistant,
            parts: [UIMessagePart.Tool(
                toolCallId: "rep-scope",
                toolName: "subagent_report",
                input: "{\"summary\":\"scoped run\"}",
                output: [],
                approvalState: ToolApprovalState.Auto.shared,
                streamIndex: nil,
                metadata: nil
            )]
        )
        let finalText = makeMessage(role: MessageRole.assistant, parts: [UIMessagePart.Text(text: "Done.", metadata: nil)])
        let provider = ScriptedProvider([reportCall, finalText])
        let runner = SubAgentRunner(taskStore: IOSAdvancedTaskStore(
            userDefaults: UserDefaults(suiteName: "subagent-scope-\(UUID().uuidString)")!,
            storageKey: "tasks"
        ))

        let result = await runner.runViaEngine(
            objective: "Scoped search",
            roleId: "explorer",
            requestedToolScope: ["search_web", "workspace_file_list", "nonsense_tool"],
            providerSetting: makeProviderSetting(),
            modelId: "test-model",
            parentToolExecutors: [:],
            provider: provider
        )

        // Unknown/out-of-allowlist tools are narrowed out and reported, not run.
        XCTAssertTrue(result.contains("\"removed_tools\""), result)
        XCTAssertTrue(result.contains("nonsense_tool"), result)
        XCTAssertTrue(provider.seenToolNames.contains("search_web"))
        XCTAssertTrue(provider.seenToolNames.contains("workspace_file_list"))
        XCTAssertFalse(provider.seenToolNames.contains("nonsense_tool"))
    }

    func testRunViaEnginePersistsExecutionMetadataForShortCompletion() async throws {
        let suiteName = "subagent-metadata-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = IOSAdvancedTaskStore(userDefaults: defaults, storageKey: "tasks")
        let runner = SubAgentRunner(taskStore: store)
        let provider = ScriptedProvider([
            makeMessage(role: MessageRole.assistant, parts: [UIMessagePart.Text(text: "Done.", metadata: nil)])
        ])

        _ = await runner.runViaEngine(
            objective: "Short metadata run",
            providerSetting: makeProviderSetting(),
            modelId: "test-model",
            parentToolExecutors: [:],
            sourceConversationId: "conversation-1",
            provider: provider
        )

        let task = try XCTUnwrap(store.recent(kind: .subAgent, limit: 1).first)
        XCTAssertEqual(task.status, .completed)
        XCTAssertEqual(task.metadata["source_conversation_id"], "conversation-1")
        let executionID = try XCTUnwrap(task.metadata["execution_id"])
        XCTAssertFalse(executionID.isEmpty)
        let started = try XCTUnwrap(task.metadata["execution_started_at"].flatMap(Double.init))
        let finished = try XCTUnwrap(task.metadata["execution_finished_at"].flatMap(Double.init))
        XCTAssertGreaterThanOrEqual(finished, started)
        let data = try XCTUnwrap(task.metadata["public_output"]?.data(using: .utf8))
        let output = try JSONDecoder().decode(IOSSubAgentOutputSnapshot.self, from: data)
        XCTAssertEqual(output.summary, "Done.")
        XCTAssertTrue(output.isFinal)
    }

    func testReloadMarksOnlyPersistedNonTerminalSubAgentInterrupted() throws {
        let suiteName = "subagent-recovery-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let first = IOSAdvancedTaskStore(userDefaults: defaults, storageKey: "tasks")
        let running = first.startTask(
            kind: .subAgent,
            title: "running",
            objective: "keep the old row",
            roleId: "explorer",
            now: Date(timeIntervalSince1970: 100)
        )
        first.appendLog(id: running.id, chunk: "partial output", now: Date(timeIntervalSince1970: 101))
        let completed = first.startTask(
            kind: .subAgent,
            title: "completed",
            objective: "already done",
            roleId: "explorer",
            now: Date(timeIntervalSince1970: 100)
        )
        _ = first.updateTask(
            id: completed.id,
            status: .completed,
            resultSummary: "done",
            cancelCapability: false,
            now: Date(timeIntervalSince1970: 102)
        )

        let reloaded = IOSAdvancedTaskStore(userDefaults: defaults, storageKey: "tasks")
        let restoredRunning = try XCTUnwrap(reloaded.task(id: running.id))
        XCTAssertEqual(restoredRunning.status, .interrupted)
        XCTAssertEqual(restoredRunning.logTail, "partial output")
        XCTAssertEqual(reloaded.task(id: completed.id)?.status, .completed)
    }
}
