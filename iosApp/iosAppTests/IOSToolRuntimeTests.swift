import XCTest
import Shared
@testable import iosApp

@MainActor
final class IOSToolRuntimeTests: XCTestCase {
    func testAppleMutationApprovalUsesReadableDestructivePresentation() throws {
        let tool = UIMessagePart.Tool(
            toolCallId: "delete-event",
            toolName: IOSAppleAgentToolCatalog.calendarEventDelete,
            input: #"{"event_id":"event-123","display_title":"旧标题"}"#,
            output: [],
            approvalState: ToolApprovalState.Auto.shared,
            streamIndex: nil,
            metadata: nil
        )

        let request = try XCTUnwrap(
            ChatToolApprovalRequestBuilder.appleCapability(for: tool, reason: "日历事件将被删除。")
        )

        XCTAssertEqual(request.title, "确认日历操作")
        XCTAssertEqual(request.displayToolName, "删除日历事件")
        XCTAssertTrue(request.isDestructiveAppleAction)
        XCTAssertTrue(request.argumentsPreview.contains("事件 ID：event-123"))
        XCTAssertFalse(request.argumentsPreview.contains("display_title"))
    }

    func testAppleCreateApprovalSummarizesTitleAndDates() throws {
        let tool = UIMessagePart.Tool(
            toolCallId: "create-event",
            toolName: IOSAppleAgentToolCatalog.calendarEventCreate,
            input: #"{"title":"产品评审","start_at":"2026-09-02T02:00:00Z","end_at":"2026-09-02T03:00:00Z"}"#,
            output: [],
            approvalState: ToolApprovalState.Auto.shared,
            streamIndex: nil,
            metadata: nil
        )

        let request = try XCTUnwrap(
            ChatToolApprovalRequestBuilder.appleCapability(for: tool, reason: "将写入 Apple 日历。")
        )

        XCTAssertFalse(request.isDestructiveAppleAction)
        XCTAssertTrue(request.argumentsPreview.contains("标题：产品评审"))
        XCTAssertTrue(request.argumentsPreview.contains("开始：2026-09-02T02:00:00Z"))
        XCTAssertTrue(request.argumentsPreview.contains("结束：2026-09-02T03:00:00Z"))
    }

    func testTerminalToolFailureOutputIsStructuredAndRecognized() throws {
        let output = ChatToolOutputFormatter.toolFailureJSON(
            toolName: "search_web",
            reason: "The generation ended before this tool could run."
        )

        let data = try XCTUnwrap(output.data(using: .utf8))
        let payload = try XCTUnwrap(
            JSONSerialization.jsonObject(with: data) as? [String: Any]
        )
        XCTAssertEqual(payload["ok"] as? Bool, false)
        XCTAssertEqual(payload["tool"] as? String, "search_web")
        XCTAssertEqual(
            ChatToolOutputFormatter.failureReason(
                from: [UIMessagePart.Text(text: output, metadata: nil)]
            ),
            "The generation ended before this tool could run."
        )
        let tool = UIMessagePart.Tool(
            toolCallId: "terminal-failure",
            toolName: "search_web",
            input: #"{"query":"swift"}"#,
            output: [UIMessagePart.Text(text: output, metadata: nil)],
            approvalState: ToolApprovalState.Auto.shared,
            streamIndex: nil,
            metadata: nil
        )
        XCTAssertEqual(ChatToolStepModel(tool: tool).state, .failed)
    }

    func testFileReadWithoutGrantNeedsUserAction() {
        let runtime = IOSToolRuntime(
            permissionStore: IOSPermissionStore(userDefaults: isolatedDefaults()),
            documentStore: DocumentAccessStore()
        )
        let decision = runtime.resolve(
            request: IOSToolInvocationRequest(
                toolName: "file_read_selected",
                operation: "read_preview",
                scopeDigest: "missing",
                payloadDigest: "missing",
                isUserInitiated: true
            )
        )

        guard case .needsUserAction = decision else {
            return XCTFail("Expected needsUserAction, got \(decision)")
        }
    }

    func testLegacyEngineFailuresRemainFailedInTimeline() {
        for text in [#"{"error":"network down"}"#, #"{"denied":"policy blocks this"}"#] {
            let tool = UIMessagePart.Tool(
                toolCallId: "legacy-failure",
                toolName: "search_web",
                input: "{}",
                output: [UIMessagePart.Text(text: text, metadata: nil)],
                approvalState: ToolApprovalState.Auto.shared,
                streamIndex: nil,
                metadata: nil
            )
            XCTAssertEqual(ChatToolStepModel(tool: tool).state, .failed)
        }
        XCTAssertNil(ChatToolOutputFormatter.failureReason(from: [
            UIMessagePart.Text(text: #"{"ok":true,"error":"reported field"}"#, metadata: nil)
        ]))
    }

    func testDisabledPolicyDeniesFileRead() throws {
        let defaults = isolatedDefaults()
        let permissionStore = IOSPermissionStore(userDefaults: defaults)
        let documentStore = DocumentAccessStore()
        let capability = try XCTUnwrap(IOSCapabilityRegistry.capabilities.first { $0.id == "ios.files.selected_read" })
        permissionStore.setPolicy(.disabled, for: capability)
        let grant = documentStore.registerPickedFile(try makeTempFile(size: 16))
        let runtime = IOSToolRuntime(permissionStore: permissionStore, documentStore: documentStore)

        let decision = runtime.resolve(
            request: IOSToolInvocationRequest(
                toolName: grant.toolName,
                operation: grant.operation,
                scopeDigest: grant.scopeDigest,
                payloadDigest: grant.payloadDigest,
                isUserInitiated: true
            )
        )

        guard case .deny = decision else {
            return XCTFail("Expected deny, got \(decision)")
        }
    }

    func testRunScopedPolicyIsNormalizedBeforeRuntimeResolve() throws {
        let defaults = isolatedDefaults()
        let permissionStore = IOSPermissionStore(userDefaults: defaults)
        let documentStore = DocumentAccessStore()
        let capability = try XCTUnwrap(IOSCapabilityRegistry.capabilities.first { $0.id == "ios.files.selected_read" })
        permissionStore.setPolicy(.allowOncePerRun, for: capability)
        XCTAssertEqual(permissionStore.policy(for: capability), .askEveryTime)
        let grant = documentStore.registerPickedFile(try makeTempFile(size: 16))
        let runtime = IOSToolRuntime(permissionStore: permissionStore, documentStore: documentStore)

        let decision = runtime.resolve(
            request: IOSToolInvocationRequest(
                toolName: grant.toolName,
                operation: grant.operation,
                scopeDigest: grant.scopeDigest,
                payloadDigest: grant.payloadDigest,
                isUserInitiated: false
            )
        )

        guard case .needsUserAction = decision else {
            return XCTFail("Expected needsUserAction, got \(decision)")
        }
    }

    func testScopeToolOrPayloadMismatchDenies() throws {
        let documentStore = DocumentAccessStore()
        let grant = documentStore.registerPickedFile(try makeTempFile(size: 16))
        let runtime = IOSToolRuntime(
            permissionStore: IOSPermissionStore(userDefaults: isolatedDefaults()),
            documentStore: documentStore
        )

        let requests = [
            IOSToolInvocationRequest(
                toolName: "other_tool",
                operation: grant.operation,
                scopeDigest: grant.scopeDigest,
                payloadDigest: grant.payloadDigest,
                isUserInitiated: true
            ),
            IOSToolInvocationRequest(
                toolName: grant.toolName,
                operation: grant.operation,
                scopeDigest: "wrong-scope",
                payloadDigest: grant.payloadDigest,
                isUserInitiated: true
            ),
            IOSToolInvocationRequest(
                toolName: grant.toolName,
                operation: grant.operation,
                scopeDigest: grant.scopeDigest,
                payloadDigest: "wrong-payload",
                isUserInitiated: true
            )
        ]

        for request in requests {
            let decision = runtime.resolve(request: request)
            guard case .deny = decision else {
                return XCTFail("Expected deny for \(request), got \(decision)")
            }
        }
    }

    func testValidGrantAllowsOnlyOnce() async throws {
        let documentStore = DocumentAccessStore()
        let grant = documentStore.registerPickedFile(try makeTempFile(size: 16))
        let runtime = IOSToolRuntime(
            permissionStore: IOSPermissionStore(userDefaults: isolatedDefaults()),
            documentStore: documentStore
        )
        let request = IOSToolInvocationRequest(
            toolName: grant.toolName,
            operation: grant.operation,
            scopeDigest: grant.scopeDigest,
            payloadDigest: grant.payloadDigest,
            isUserInitiated: true
        )

        let firstResult = await runtime.executeFileReadSelected(request: request)
        guard case .success = firstResult else {
            return XCTFail("Expected success, got \(firstResult)")
        }

        let secondDecision = runtime.resolve(request: request)
        guard case .deny = secondDecision else {
            return XCTFail("Expected second use to deny, got \(secondDecision)")
        }
    }

    func testSubAgentLegacyApprovalPolicyMigratesAndDispatchesWithoutPrompt() async throws {
        let defaults = isolatedDefaults()
        defaults.set(
            ["ios.agent.subagent_dispatch": IOSAgentPermissionPolicy.askEveryTime.rawValue],
            forKey: "app.amber.ios.permissionPolicies.v2"
        )
        let permissionStore = IOSPermissionStore(userDefaults: defaults, taskStore: nil)
        let capability = try XCTUnwrap(
            IOSCapabilityRegistry.capabilities.first { $0.id == "ios.agent.subagent_dispatch" }
        )
        let localToolExecutor = IOSLocalToolExecutor(
            permissionStore: permissionStore,
            documentStore: DocumentAccessStore(),
            workspaceStore: IOSWorkspaceStore(
                baseDirectory: FileManager.default.temporaryDirectory
                    .appendingPathComponent("subagent-permission-\(UUID().uuidString)")
            )
        )
        let runtime = ChatToolRuntime(
            settingsStore: SettingsStore(),
            sharedSettings: IOSSharedSettingsStore(userDefaults: defaults),
            localToolExecutor: localToolExecutor,
            searchTransport: IOSURLSessionSearchHTTPTransport(),
            mcpManager: IOSMcpManager(serverProvider: { [] })
        )

        let provider = IOSCouncilRoomRunner.makeProviderSetting(
            baseUrl: "https://example.com/v1",
            apiKey: "test-key"
        )
        let model = Model(
            modelId: "subagent-permission-test",
            displayName: "SubAgent Permission Test",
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
            tools: ToolKt.iosToolDeclarations(names: ["subagent_dispatch"]),
            reasoningLevel: .off,
            customHeaders: [],
            customBody: []
        )
        let toolCall = UIMessagePart.Tool(
            toolCallId: "subagent-permission",
            toolName: "subagent_dispatch",
            input: #"{"objective":"审查后台状态","role_id":"invalid-test-role"}"#,
            output: [],
            approvalState: ToolApprovalState.Auto.shared,
            streamIndex: nil,
            metadata: nil
        )
        let assistant = UIMessage.companion.assistant(prompt: "")
        let context = ChatPendingToolApproval(
            toolCall: toolCall,
            providerSetting: provider,
            params: params,
            runId: "run-1",
            startedAt: 1,
            inputDigest: "digest",
            conversationId: nil,
            baseMessages: [assistant]
        )

        XCTAssertEqual(permissionStore.policy(for: capability), .autoApprove)
        XCTAssertEqual(permissionStore.availablePolicies(for: capability), [.disabled, .autoApprove])

        let foreground = await runtime.execute(
            ChatPendingToolCall(kind: .advanced, toolCall: toolCall),
            context: context
        )
        guard case .completed = foreground else {
            return XCTFail("SubAgent orchestration must not pause for approval, got \(foreground)")
        }

        let backgroundExecutor = IOSToolRuntimeUncheckedExecutorBox(try XCTUnwrap(
            runtime.backgroundToolExecutors(
                providerSetting: provider,
                params: params,
                runId: "run-1"
            )["subagent_dispatch"]
        ))
        let background = await backgroundExecutor.execute(
            name: "subagent_dispatch",
            arguments: toolCall.input,
            isUserInitiated: false
        )
        guard case .filled(let output) = background else {
            return XCTFail("Enabled SubAgent must also dispatch in background, got \(background)")
        }
        XCTAssertTrue(output.contains("Unknown sub-agent role_id"), output)
    }

    func testCouncilApprovalCardUsesCouncilIdentity() throws {
        let call = UIMessagePart.Tool(
            toolCallId: "council-approval",
            toolName: "model_council_run",
            input: #"{"objective":"审查后台状态","max_seats":3}"#,
            output: [],
            approvalState: ToolApprovalState.Auto.shared,
            streamIndex: nil,
            metadata: nil
        )

        let request = try XCTUnwrap(ChatToolApprovalRequestBuilder.council(
            for: call,
            reason: "需要确认"
        ))

        XCTAssertEqual(request.title, "启动模型议会")
        XCTAssertEqual(request.capabilityId, "ios.agent.model_council_run")
        XCTAssertEqual(request.objectivePreview, "审查后台状态")
        XCTAssertEqual(request.maxSeats, 3)
    }

    // MARK: - 工具输出漏斗收口（真机 1MB Exa 全文 bug 的兜底层）

    private func makeRuntime(workspaceStore: IOSWorkspaceStore? = nil,
                             grants: ChatToolRuntime.TerminalSessionGrants = .init()) -> ChatToolRuntime {
        ChatToolRuntime(
            settingsStore: SettingsStore(),
            sharedSettings: IOSSharedSettingsStore(userDefaults: isolatedDefaults()),
            localToolExecutor: nil,
            searchTransport: IOSURLSessionSearchHTTPTransport(),
            mcpManager: IOSMcpManager(serverProvider: { [] }),
            workspaceStore: workspaceStore ?? IOSWorkspaceStore(), terminalSessionGrants: grants
        )
    }

    private func makeAssistantMessage(parts: [UIMessagePart]) -> UIMessage {
        UIMessage(
            id: KotlinUuid.companion.random(),
            role: MessageRole.assistant,
            parts: parts,
            annotations: [],
            createdAt: Kotlinx_datetimeLocalDateTime(
                year: 2026, month: 6, day: 20, hour: 0, minute: 0, second: 0, nanosecond: 0
            ),
            finishedAt: nil,
            modelId: nil,
            usage: nil,
            translation: nil
        )
    }

    private func makePendingToolCall(toolName: String = "search_web", toolCallId: String = "funnel-cap") -> UIMessagePart.Tool {
        UIMessagePart.Tool(
            toolCallId: toolCallId,
            toolName: toolName,
            input: #"{"query":"x"}"#,
            output: [],
            approvalState: ToolApprovalState.Auto.shared,
            streamIndex: nil,
            metadata: nil
        )
    }

    private func cappedText(from resolved: [UIMessage], toolCallId: String = "funnel-cap") throws -> String {
        let finished = try XCTUnwrap(
            resolved.flatMap(\.parts).compactMap { $0 as? UIMessagePart.Tool }
                .first { $0.toolCallId == toolCallId }
        )
        let text = try XCTUnwrap(finished.output.first as? UIMessagePart.Text)
        return text.text
    }

    func testFunnelCapsGiantPlainTextOutputWithTruncationMarker() throws {
        let runtime = makeRuntime()
        let toolCall = makePendingToolCall()
        let messages = [makeAssistantMessage(parts: [toolCall])]
        let giant = String(repeating: "abcdefghij", count: 300_000) // 3M chars

        let resolved = runtime.messagesByFinishingToolCall(toolCall, outputText: giant, in: messages)
        let text = try cappedText(from: resolved)

        XCTAssertLessThanOrEqual(text.count, IOSToolOutputLimits.maxRichOutputChars + 256)
        XCTAssertTrue(text.hasPrefix("abcdefghij"))
        XCTAssertTrue(text.contains("…[truncated"))
        XCTAssertTrue(text.contains("/workspace/tool-outputs/"), "Oversized output must spill to a workspace temp artifact with path pointer")
    }

    func testTaintedSSHRespectsApprovalScopeAndReviewMode() async throws {
        let cards = ChatApprovalCards()
        let runtime = makeRuntime(grants: cards.terminalSessionGrants)
        let ssh = makePendingToolCall(toolName: "terminal_execute", toolCallId: UUID().uuidString)
        let conversation = KotlinUuid.companion.random()
        let capability = try XCTUnwrap(IOSCapabilityRegistry.capability(forToolName: ssh.toolName))
        let read = UIMessagePart.Tool(toolCallId: "web", toolName: "scrape_web", input: "{}",
            output: [UIMessagePart.Text(text: "page", metadata: nil)], approvalState: ToolApprovalState.Auto.shared,
            streamIndex: nil, metadata: nil)
        let tainted = IOSTaintEgressGate.currentTurnIsTainted([makeAssistantMessage(parts: [read])])
        func tightened(_ managed: Bool, _ run: String, _ chat: KotlinUuid) async -> Bool {
            let policy = IOSExecutionPolicySnapshot(capabilityPolicies: [:], globalAutoApproveEnabled: true,
                highRiskAutoApproveEnabled: managed, execJavaScriptEnabled: false, webSearchEnabled: true)
            return await runtime.withExecutionPolicy(policy) {
                await IOSTaintEgressGate.$requiresHumanApproval.withValue(tainted) {
                    await runtime.shouldTightenAutoApproval(toolCall: ssh, recentUserTexts: [], runId: run,
                                                           conversationId: chat, toolExposureBridge: nil)
                }
            }
        }
        let managed = await tightened(true, "managed", conversation)
        XCTAssertFalse(managed)
        let daily = await tightened(false, "daily", conversation)
        XCTAssertTrue(daily)
        let reasons = try XCTUnwrap(runtime.autoApprovalGate.escalationReasons(requestId: ssh.toolCallId))
        let message = JevAutoApprovalEscalationNote(reasons: reasons).message
        XCTAssertTrue(message.contains("外发安全保护"))
        XCTAssertFalse(message.contains("智能风控复核"))
        XCTAssertTrue(JevAutoApprovalEscalationNote(reasons: ["破坏性"]).message.contains("智能风控复核"))
        var settings = IOSJevSettings()
        settings.setMode(.active, for: .autoApprovalGate)
        runtime.sharedSettings.updateJevSettings(settings)
        let reviewed = await tightened(true, "review", conversation)
        XCTAssertTrue(reviewed)
        let previous = makeRuntime(grants: cards.terminalSessionGrants)
        previous.autoApproveIshForSession(runId: "daily", conversationId: conversation, capabilityId: capability.id)
        let same = await tightened(false, "next", conversation)
        XCTAssertFalse(same)
        let other = KotlinUuid.companion.random()
        let different = await tightened(false, "other", other)
        XCTAssertTrue(different)
        runtime.autoApproveIshForRun("other")
        let granted = await tightened(false, "other", other)
        XCTAssertFalse(granted)
    }

    func testTaintedTerminalGrantDoesNotAuthorizeSubAgent() async throws {
        let runtime = makeRuntime()
        runtime.autoApproveIshForRun("parent")
        func granted() -> Bool {
            runtime.isIshAutoApproved(toolName: "terminal_execute", input: "{}", runId: "parent", conversationId: nil)
        }
        XCTAssertTrue(granted())
        let result = await IOSTaintEgressGate.$requiresHumanApproval.withValue(true) {
            XCTAssertTrue(granted())
            return await runtime.executeSubAgentParentTool(
                name: "wm_type", arguments: "{}", runId: "parent", conversationId: "conversation"
            )
        }
        guard case .needsApproval(let reason) = result else {
            return XCTFail("Tainted subagent writes must pause for the parent")
        }
        XCTAssertEqual(reason, IOSTaintEgressGate.reasonLabel)
        XCTAssertTrue(granted())
    }

    func testTaintedAllowlistedShortcutRequiresApproval() async throws {
        let runtime = makeRuntime()
        let allowlist = IOSShortcutAllowlistStore.shared
        let priorEntries = allowlist.entries
        defer { allowlist.setEntries(priorEntries) }
        allowlist.setEntries(["打开客厅灯"])

        let model = Model(
            modelId: "gpt-4o-mini",
            displayName: "GPT-4o Mini",
            id: KotlinUuid.companion.random(),
            type: .chat,
            customHeaders: [],
            customBodies: [],
            inputModalities: [],
            outputModalities: [],
            abilities: [],
            tools: Set<BuiltInTools>(),
            contextWindowTokens: nil,
            providerOverwrite: nil
        )
        let provider = IOSCouncilRoomRunner.makeProviderSetting(
            baseUrl: "https://example.com/v1",
            apiKey: "test-key"
        )
        let params = TextGenerationParams(
            model: model,
            temperature: nil,
            topP: nil,
            maxTokens: nil,
            tools: IOSShortcutRunnerToolCatalog.declarations,
            reasoningLevel: .off,
            customHeaders: [],
            customBody: []
        )
        let toolCall = UIMessagePart.Tool(
            toolCallId: "shortcut-taint-1",
            toolName: IOSShortcutRunnerToolCatalog.toolName,
            input: #"{"name":"打开客厅灯","input":"secret"}"#,
            output: [],
            approvalState: ToolApprovalState.Auto.shared,
            streamIndex: nil,
            metadata: nil
        )
        let context = ChatPendingToolApproval(
            toolCall: toolCall,
            providerSetting: provider,
            params: params,
            runId: "run-shortcut-taint",
            startedAt: 1,
            inputDigest: "digest",
            conversationId: nil,
            baseMessages: [UIMessage.companion.assistant(prompt: "")]
        )
        let outcome = await IOSTaintEgressGate.$requiresHumanApproval.withValue(true) {
            await runtime.execute(
                ChatPendingToolCall(kind: .advanced, toolCall: toolCall),
                context: context
            )
        }
        guard case .waitingForApproval(.mcp(let request)) = outcome else {
            return XCTFail("Tainted allowlisted shortcut must pause for approval, got \(outcome)")
        }
        XCTAssertEqual(request.toolName, IOSShortcutRunnerToolCatalog.toolName)
        XCTAssertEqual(request.reason, IOSTaintEgressGate.reasonLabel)
    }

    func testSpillsWithSharedCallIdPrefixDoNotOverwriteEachOther() throws {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temp) }
        let workspace = IOSWorkspaceStore(baseDirectory: temp)
        let now = Date()
        let first = try XCTUnwrap(workspace.saveToolOutputSpill(
            toolName: "scrape_web", toolCallId: "call_same_prefix_001", content: "first", now: now))
        let second = try XCTUnwrap(workspace.saveToolOutputSpill(
            toolName: "scrape_web", toolCallId: "call_same_prefix_002", content: "second", now: now))
        XCTAssertNotEqual(first.workspacePath, second.workspacePath)
    }

    func testDynamicToolOutputBudgetScalesWithContextWindowAndSpillsReadableWorkspaceArtifact() async throws {
        // Standard vs rich content scaling inside [64K, 240K]
        let standardSmall = IOSToolOutputLimits.maxOutputChars(forToolName: "search_web", contextWindowTokens: 128_000)
        let standardLarge = IOSToolOutputLimits.maxOutputChars(forToolName: "search_web", contextWindowTokens: 400_000)
        let richSmall = IOSToolOutputLimits.maxOutputChars(forToolName: "scrape_web", contextWindowTokens: 128_000)
        let richLarge = IOSToolOutputLimits.maxOutputChars(forToolName: "scrape_web", contextWindowTokens: 400_000)
        XCTAssertEqual(standardSmall, 64_000)
        XCTAssertEqual(standardLarge, 80_000)
        XCTAssertEqual(richSmall, 160_000)
        XCTAssertEqual(richLarge, 240_000)

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("ToolSpill-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let workspace = IOSWorkspaceStore(baseDirectory: tempDir)
        let runtime = makeRuntime(workspaceStore: workspace)
        let toolCall = makePendingToolCall(toolName: "scrape_web")
        let messages = [makeAssistantMessage(parts: [toolCall])]
        let lines = (1...6_000).map { "LINE-\($0): " + String(repeating: "x", count: 50) }.joined(separator: "\n")

        let resolved = runtime.messagesByFinishingToolCall(
            toolCall,
            outputParts: [UIMessagePart.Text(text: lines, metadata: nil)],
            in: messages,
            contextWindowTokens: 128_000
        )
        let preview = try cappedText(from: resolved)
        XCTAssertLessThanOrEqual(preview.count, 160_000)
        XCTAssertTrue(preview.hasPrefix("LINE-1:"))
        XCTAssertTrue(preview.contains("LINE-6000:"), "Plain text cap preserves both head and tail preview")
        let pathRange = try XCTUnwrap(preview.range(of: #"/workspace/tool-outputs/[^\s\)\.]+\.txt"#, options: .regularExpression))
        let spillPath = String(preview[pathRange])

        // Model can read back arbitrary slices of the spilled file via workspace_file_read without polluting user files.
        XCTAssertTrue(workspace.files.isEmpty)
        XCTAssertTrue(workspace.artifacts.isEmpty)
        let readJSON = await workspace.executeTool(
            toolName: "workspace_file_read",
            input: #"{"path":"\#(spillPath)","start_line":3000,"end_line":3002}"#
        )
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(readJSON.utf8)) as? [String: Any])
        XCTAssertEqual(payload["ok"] as? Bool, true)
        XCTAssertTrue((payload["text"] as? String)?.contains("LINE-3000:") == true)
        XCTAssertTrue((payload["text"] as? String)?.contains("LINE-3002:") == true)
    }

    func testFunnelCapsGiantJSONFailureOutputKeepingOkFalseContract() throws {
        let runtime = makeRuntime()
        let toolCall = makePendingToolCall()
        let messages = [makeAssistantMessage(parts: [toolCall])]
        let giantReason = String(repeating: "很长的失败原因说明", count: 80_000)
        let output = ChatToolOutputFormatter.toolFailureJSON(toolName: "search_web", reason: giantReason)

        let resolved = runtime.messagesByFinishingToolCall(toolCall, outputText: output, in: messages)
        let text = try cappedText(from: resolved)

        XCTAssertLessThanOrEqual(text.count, IOSToolOutputLimits.maxStandardOutputChars + 256)
        // 保形：仍可解析，ok:false 判定键保留，failureReason 契约不破坏。
        let data = try XCTUnwrap(text.data(using: .utf8))
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(payload["ok"] as? Bool, false)
        XCTAssertEqual(payload["tool"] as? String, "search_web")
        XCTAssertNotNil(
            ChatToolOutputFormatter.failureReason(from: [UIMessagePart.Text(text: text, metadata: nil)])
        )
    }

    func testStructuredOutputCapKeepsSurroundingMediaAndTextMetadata() throws {
        let raw = String(decoding: try JSONSerialization.data(withJSONObject: [
            "ok": true, "text": String(repeating: "result", count: 2_000)
        ]), as: UTF8.self)
        let text = IosToolOutputJsonBridge.shared.mergeTextMetadata(
            part: UIMessagePart.Text(text: raw, metadata: nil),
            updates: ["app.amber.media.origin": "fixture"]
        )
        let image = UIMessagePart.Image(url: "https://example.com/image.png", metadata: nil)
        let video = UIMessagePart.Video(url: "https://example.com/clip.mp4", mime: "video/mp4", metadata: nil)
        let capped = ChatToolOutputFormatter.cappedToolOutputParts([image, text, video], maxChars: 512)

        XCTAssertEqual(capped.count, 3, "Truncating one JSON text must preserve surrounding media")
        guard capped.count == 3 else { return }
        XCTAssertTrue(capped[0] === image)
        XCTAssertTrue(capped[2] === video)
        let cappedText = try XCTUnwrap(capped[1] as? UIMessagePart.Text)
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(cappedText.text.utf8)) as? [String: Any])
        XCTAssertEqual(payload["ok"] as? Bool, true)
        XCTAssertEqual(payload["truncated"] as? Bool, true)
        XCTAssertLessThan(cappedText.text.count, raw.count)
        XCTAssertEqual(IosToolOutputJsonBridge.shared.metadataString(part: cappedText, key: "app.amber.media.origin"), "fixture")
    }

    func testFunnelCapsGiantJSONSuccessOutputKeepingStructure() throws {
        let runtime = makeRuntime()
        let toolCall = makePendingToolCall(toolName: "mcp_call")
        let messages = [makeAssistantMessage(parts: [toolCall])]
        let giant = String(repeating: "内容", count: 100_000)
        let raw = try XCTUnwrap(
            String(
                data: JSONSerialization.data(withJSONObject: ["ok": true, "status": "ok", "text": giant]),
                encoding: .utf8
            )
        )

        let resolved = runtime.messagesByFinishingToolCall(toolCall, outputText: raw, in: messages)
        let text = try cappedText(from: resolved)

        XCTAssertLessThanOrEqual(text.count, IOSToolOutputLimits.maxStandardOutputChars + 256)
        let data = try XCTUnwrap(text.data(using: .utf8))
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(payload["ok"] as? Bool, true)
        XCTAssertEqual(payload["status"] as? String, "ok")
        XCTAssertEqual(payload["truncated"] as? Bool, true)
        XCTAssertTrue((payload["text"] as? String)?.count ?? 0 < giant.count)
    }

    func testWebMountOutputTruncationPreservesActionReferences() throws {
        let snapshot = "document-1234567890:revision-1234567890"
        let nodes: [[String: Any]] = (0..<24).map { index in
            [
                "ref": "document-1234567890:frame-f1:element-\(index)",
                "interactive_target_ref": "document-1234567890:frame-f1:parent-\(index)",
                "name": String(repeating: "Search field description ", count: 4)
            ]
        }
        let raw = String(data: try JSONSerialization.data(withJSONObject: [
            "ok": true,
            "status": "dispatched_unverified",
            "snapshot_id": snapshot,
            "elements": nodes
        ]), encoding: .utf8)!

        let parts = ChatToolOutputFormatter.cappedToolOutputParts(
            [UIMessagePart.Text(text: raw, metadata: nil)], maxChars: 3_600
        )
        let text = try XCTUnwrap(parts.first as? UIMessagePart.Text).text
        let payload = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]
        )
        let cappedNodes = try XCTUnwrap(payload["elements"] as? [[String: Any]])

        XCTAssertEqual(payload["snapshot_id"] as? String, snapshot)
        XCTAssertEqual(payload["status"] as? String, "dispatched_unverified")
        XCTAssertEqual(payload["truncated"] as? Bool, true)
        XCTAssertLessThanOrEqual(text.count, 3_600 + 64)
        XCTAssertEqual(cappedNodes.count, nodes.count)
        for (original, capped) in zip(nodes, cappedNodes) {
            XCTAssertEqual(capped["ref"] as? String, original["ref"] as? String)
            XCTAssertEqual(capped["interactive_target_ref"] as? String, original["interactive_target_ref"] as? String)
        }
    }

    func testFunnelDoesNotDoubleTruncateCompactedOutputs() throws {
        let runtime = makeRuntime()
        let toolCall = makePendingToolCall()
        let messages = [makeAssistantMessage(parts: [toolCall])]
        let output = """
        \(ContextCompactionEditTestSupport.compactedToolOutputMarker) — original result trimmed to a preview.
        \(String(repeating: "预览内容", count: 30_000))
        """

        let resolved = runtime.messagesByFinishingToolCall(toolCall, outputText: output, in: messages)
        let text = try cappedText(from: resolved)

        // 已带压缩标记的输出豁免：不二次截断，原样保留。
        XCTAssertEqual(text, output)
    }

    func testWebMountOnlyInterruptedActionIsPromotedToOutcomeUnknown() {
        let runtime = makeRuntime()
        let outcomes = [
            (status: "unknown_after_action", ok: false, expected: true),
            (status: "ambiguous", ok: false, expected: false),
            (status: "dispatched_unverified", ok: true, expected: false),
        ]

        for outcome in outcomes {
            let toolCallId = "wm-\(outcome.status)"
            let toolCall = makePendingToolCall(toolName: "wm_click", toolCallId: toolCallId)
            let resolved = runtime.messagesByFinishingToolCall(
                toolCall,
                outputText: #"{"ok":\#(outcome.ok),"status":"\#(outcome.status)","may_have_applied":true}"#,
                in: [makeAssistantMessage(parts: [toolCall])]
            )

            XCTAssertEqual(
                runtime.isWebMountOutcomeUnknown(in: resolved, toolCallId: toolCallId),
                outcome.expected,
                outcome.status
            )
        }
    }

    private func makeTempFile(size: Int) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension("txt")
        try Data(repeating: 65, count: size).write(to: url)
        return url
    }

    private func isolatedDefaults() -> UserDefaults {
        let suiteName = "app.amber.ios.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        return defaults
    }
}

private final class IOSToolRuntimeUncheckedExecutorBox: @unchecked Sendable {
    private let base: any IOSToolExecutor

    init(_ base: any IOSToolExecutor) {
        self.base = base
    }

    func execute(
        name: String,
        arguments: String,
        isUserInitiated: Bool
    ) async -> IOSAgentToolOutcome {
        await base.execute(
            name: name,
            arguments: arguments,
            isUserInitiated: isUserInitiated
        )
    }
}
