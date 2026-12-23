import BackgroundTasks
import UIKit
import XCTest
@preconcurrency import Shared
@testable import iosApp

@MainActor
final class IOSChatBackgroundExecutionTests: XCTestCase {
    @MainActor private final class Audio: BackgroundAudioKeepAliveControlling {
        var isActive = false
        var isStartingOrActive: Bool { isActive }
        func start() { isActive = true }
        func stop() { isActive = false }
    }

    @MainActor private final class Assertions {
        let audio = Audio()
        var expirations: [() -> Void] = []
        var submissions: [String] = []

        func keepAlive(audioEnabled: Bool, foreground: Bool = true,
                       idleReleaseGraceNanoseconds: UInt64 = 60_000_000_000) -> BackgroundGenerationKeepAlive {
            BackgroundGenerationKeepAlive(
                beginBackgroundTask: { [self] _, expire in
                    expirations.append(expire)
                    return UIBackgroundTaskIdentifier(rawValue: expirations.count)
                },
                endBackgroundTask: { _ in },
                submitTaskRequest: { [self] in submissions.append($0.identifier) },
                cancelTaskRequest: { _ in },
                registerLaunchHandler: { _, _ in true },
                isApplicationForeground: { foreground },
                audioKeepAlive: audio,
                isAudioKeepAliveEnabled: { audioEnabled },
                idleReleaseGraceNanoseconds: idleReleaseGraceNanoseconds
            )
        }
    }

    private actor Provider: IOSAgentTextProvider {
        var started = Set<String>()
        var released = Set<String>()
        var callCount = 0
        var resumedWithToolResult = false
        var resumedWithSystemPrompt = false
        let emitTool: Bool
        init(emitTool: Bool = false) { self.emitTool = emitTool }
        func release(_ modelId: String) { released.insert(modelId) }
        func hasStarted(_ modelId: String) -> Bool { started.contains(modelId) }

        private func beginRequest(_ modelId: String, hasToolResult: Bool, hasSystemPrompt: Bool) -> Bool {
            started.insert(modelId)
            callCount += 1
            if callCount >= 3 {
                resumedWithToolResult = hasToolResult
                resumedWithSystemPrompt = hasSystemPrompt
            }
            return emitTool && callCount == 1
        }
        private func isReleased(_ modelId: String) -> Bool { released.contains(modelId) }

        nonisolated func generateText(providerSetting: ProviderSetting, messages: [UIMessage],
                          params: TextGenerationParams) async throws -> MessageChunk {
            let modelId = params.model.modelId
            let hasToolResult = messages.flatMap(\.parts).contains {
                    guard let tool = $0 as? UIMessagePart.Tool else { return false }
                    return tool.toolCallId == "probe-list" && !tool.output.isEmpty
                }
            let hasSystemPrompt = messages.contains {
                    $0.role == .system && $0.parts.contains { ($0 as? UIMessagePart.Text)?.text == "Keep the child system context." }
                }
            let toolTurn = await beginRequest(modelId, hasToolResult: hasToolResult, hasSystemPrompt: hasSystemPrompt)
            if !toolTurn {
                while !(await isReleased(modelId)) { try await Task.sleep(for: .milliseconds(10)) }
            }
            let parts: [UIMessagePart] = toolTurn
                ? [UIMessagePart.Tool(toolCallId: "probe-list", toolName: "tools_list", input: "{}",
                    output: [], approvalState: ToolApprovalState.Auto.shared, streamIndex: nil, metadata: nil)]
                : [UIMessagePart.Text(text: "finished \(modelId)", metadata: nil)]
            return MessageChunk(
                id: UUID().uuidString, model: modelId,
                choices: [UIMessageChoice(index: 0, delta: nil,
                    message: UIMessage(id: KotlinUuid.companion.random(), role: .assistant,
                        parts: parts,
                        annotations: [], createdAt: Kotlinx_datetimeLocalDateTime(
                            year: 2026, month: 9, day: 15, hour: 0, minute: 0, second: 0, nanosecond: 0),
                        finishedAt: nil, modelId: nil, usage: nil, translation: nil),
                    finishReason: toolTurn ? "tool_calls" : "stop")], usage: nil
            )
        }
    }

    private struct Run {
        let handoff: IOSChatBackgroundHandoff
        let store: IOSConversationStore
        let runtime: ChatToolRuntime
        let directory: URL
    }

    private func makeRun(
        timeoutSeconds: TimeInterval? = 60,
        cloudObjective: String? = nil,
        modelId: String? = nil,
        reasoningLevel: ReasoningLevel = .off,
        phoneAutomaticReasoning: Bool = false,
        mode: IOSChatBackgroundHandoffMode = .continueModel,
        responseId: String? = nil
    ) async throws -> Run {
        let id = UUID().uuidString
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("background-run-\(id)")
        let store = IOSConversationStore(baseDirectory: directory)
        await store.bootstrap()
        let conversationId = try XCTUnwrap(store.currentConversation?.id)
        let model = Model(modelId: modelId ?? id, displayName: id, id: KotlinUuid.companion.random(),
            type: .chat, customHeaders: [], customBodies: [], inputModalities: [], outputModalities: [],
            abilities: modelId == "deepseek-flash" ? [.tool, .reasoning] : [],
            tools: Set<BuiltInTools>(), contextWindowTokens: nil, providerOverwrite: nil)
        let setting = ProviderSetting.OpenAI(id: KotlinUuid.companion.random(), enabled: true,
            name: "Background test", models: [model],
            balanceOption: BalanceOption(enabled: false, apiPath: "", resultPath: ""),
            builtIn: false, descriptionText: nil, shortDescriptionText: nil, apiKey: "test",
            baseUrl: "https://example.test", chatCompletionsPath: "/chat/completions",
            useResponseApi: false, authMode: .apiKey, brand: modelId == "deepseek-flash" ? .deepseek : .generic)
        let settings = IOSSharedSettingsStore(userDefaults: UserDefaults(suiteName: "background-test-\(id)")!)
        let runtime = ChatToolRuntime(settingsStore: SettingsStore(), sharedSettings: settings,
            localToolExecutor: nil, searchTransport: SearchTransport(),
            mcpManager: IOSMcpManager(serverProvider: { [] }))
        let systemMessage = UIMessage(id: KotlinUuid.companion.random(), role: .system,
            parts: [UIMessagePart.Text(text: "Keep the child system context.", metadata: nil)],
            annotations: [], createdAt: Kotlinx_datetimeLocalDateTime(
                year: 2026, month: 9, day: 15, hour: 0, minute: 0, second: 0, nanosecond: 0),
            finishedAt: nil, modelId: nil, usage: nil, translation: nil)
        let turn = cloudObjective.map { [UIMessage.companion.user(prompt: $0)] } ?? []
        var fullToolNames = ["tools_list", "workspace_file_read"]
        if cloudObjective != nil { fullToolNames.append(CrossDeviceToolNames.delegateTo) }
        let handoff = IOSChatBackgroundHandoff(runId: id,
            startedAt: Int64(Date().timeIntervalSince1970 * 1000), inputDigest: id,
            conversationId: conversationId, providerId: setting.id.toHexDashString(), providerSetting: setting,
            params: TextGenerationParams(model: model, temperature: nil, topP: nil, maxTokens: nil,
                tools: ToolKt.iosToolDeclarations(names: ["tools_list"]), reasoningLevel: reasoningLevel, customHeaders: [], customBody: []),
            uploadMessages: [systemMessage] + turn, displayMessages: turn, mode: mode,
            responseId: responseId, generativeUiRequirement: .none, generativeUiFallbackAttempted: false,
            fullToolNames: fullToolNames, subAgentTimeoutSeconds: timeoutSeconds,
            phoneAutomaticReasoning: phoneAutomaticReasoning)
        let recorded = try await IOSDurableRunStore().startChatRun(runId: id,
            startedAt: handoff.startedAt, inputDigest: id, conversationId: conversationId.toHexDashString())
        XCTAssertTrue(recorded)
        return Run(handoff: handoff, store: store, runtime: runtime, directory: directory)
    }

    private struct SearchTransport: IOSSearchHTTPTransport {
        func send(_ request: URLRequest) async throws -> (HTTPURLResponse, Data) {
            throw URLError(.unsupportedURL)
        }
    }

    private func start(_ run: Run, on coordinator: IOSChatBackgroundGenerationCoordinator) {
        XCTAssertTrue(coordinator.start(handoff: run.handoff, conversationStore: run.store,
            toolRuntime: run.runtime, liveActivityController: .shared))
    }

    private func waitUntil(_ condition: () async throws -> Bool) async throws {
        let deadline = Date().addingTimeInterval(5)
        while try await !condition(), Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        let satisfied = try await condition()
        XCTAssertTrue(satisfied)
    }

    func testEarlyPhoneHandoffEligibilityDoesNotLowerOrdinaryBackgroundRounds() async throws {
        let assertions = Assertions()
        let keepAlive = assertions.keepAlive(audioEnabled: false)
        let provider = IOSChatProgressStreamingProvider()
        let coordinator = IOSChatBackgroundGenerationCoordinator(keepAlive: keepAlive, provider: provider)
        let run = try await makeRun(modelId: "deepseek-flash", reasoningLevel: .high, phoneAutomaticReasoning: true)
        let phoneControl = IOSPhoneControlController.shared
        XCTAssertNil(phoneControl.ownerRunID)
        let wasEnabled = phoneControl.enabled
        let oldScope = phoneControl.selectedBundleIDs
        phoneControl.enabled = true
        phoneControl.selectedBundleIDs = ["app.example.target"]
        defer {
            coordinator.cancelJobs(conversationId: run.handoff.conversationId)
            phoneControl.revoke(runID: run.handoff.runId)
            phoneControl.selectedBundleIDs = oldScope
            phoneControl.enabled = wasEnabled
            try? FileManager.default.removeItem(at: run.directory)
        }
        XCTAssertTrue(phoneControl.claim(runID: run.handoff.runId, onStop: {}))
        XCTAssertTrue(run.handoff.phoneAutomaticReasoning)
        start(run, on: coordinator)
        try await waitUntil { provider.callCount == 1 }
        XCTAssertFalse(phoneControl.hasRequestedSession(runID: run.handoff.runId))
        XCTAssertEqual(provider.capturedParams.first?.reasoningLevel, .high,
                       "A background handoff may retain AUTO eligibility before any actual phone activity")
        provider.emit(IOSChatForegroundFixtures.streamChunk(delta: IOSChatForegroundFixtures.assistantMessage(parts: [
            UIMessagePart.Tool(toolCallId: "ordinary-background-list", toolName: "tools_list", input: "{}", output: [],
                              approvalState: ToolApprovalState.Auto.shared, streamIndex: nil, metadata: nil)
        ])))
        provider.finishRound()
        try await waitUntil { provider.callCount == 2 }
        XCTAssertFalse(IOSChatForegroundFixtures.toolPart(
            toolCallId: "ordinary-background-list", in: provider.latestMessages
        )?.output.isEmpty ?? true)
        XCTAssertEqual(provider.capturedParams.map(\.reasoningLevel), [.high, .high],
                       "Completing an ordinary tool cannot activate phone-specific reasoning")
        XCTAssertFalse(phoneControl.hasRequestedSession(runID: run.handoff.runId))
        provider.emit(IOSChatForegroundFixtures.streamChunk(delta: IOSChatForegroundFixtures.assistantText("finished")))
        provider.finishRound()
        try await waitUntil { coordinator.activeJobCount == 0 }
        await phoneControl.stop(runID: run.handoff.runId)
        XCTAssertTrue(keepAlive.activeLeaseIds.isEmpty)
    }

    func testClaimedPhoneContinuationAdvancesExistingLeaseForRealContentAndToolResults() async throws {
        let assertions = Assertions()
        let keepAlive = assertions.keepAlive(audioEnabled: false)
        let provider = IOSChatProgressStreamingProvider()
        let coordinator = IOSChatBackgroundGenerationCoordinator(keepAlive: keepAlive, provider: provider)
        let run = try await makeRun()
        let phoneControl = IOSPhoneControlController.shared
        XCTAssertNil(phoneControl.ownerRunID)
        let wasEnabled = phoneControl.enabled
        let oldScope = phoneControl.selectedBundleIDs
        phoneControl.enabled = true
        phoneControl.selectedBundleIDs = ["app.example.target"]
        defer {
            coordinator.cancelJobs(conversationId: run.handoff.conversationId)
            phoneControl.revoke(runID: run.handoff.runId)
            phoneControl.selectedBundleIDs = oldScope
            phoneControl.enabled = wasEnabled
            try? FileManager.default.removeItem(at: run.directory)
        }
        XCTAssertTrue(phoneControl.claim(runID: run.handoff.runId, onStop: {}))
        let leaseID = "chat-bg-\(Bundle.main.bundleIdentifier ?? "app.amber.ios").chat.\(run.handoff.runId)"
        keepAlive.begin(leaseID, title: "Amber", subtitle: "Phone continuation", submitSystemTask: false)
        keepAlive.updateProgress(leaseID, completed: 7, total: -1)
        start(run, on: coordinator)
        try await waitUntil { provider.callCount == 1 }
        XCTAssertEqual(keepAlive.activeLeaseIds, [leaseID], "Continuation must use the already held lease")
        let initial = try XCTUnwrap(iosChatBackgroundLeaseProgress(keepAlive, runID: leaseID))
        XCTAssertEqual(initial.total, -1)
        XCTAssertEqual(initial.completed, 7, "A new execution facade must not reset previously reported work")

        provider.emit(IOSChatForegroundFixtures.streamChunk(delta: IOSChatForegroundFixtures.assistantText("计划")))
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertEqual(try iosChatBackgroundLeaseProgress(keepAlive, runID: leaseID)?.completed, 8)
        provider.emit(IOSChatForegroundFixtures.streamChunk(delta: IOSChatForegroundFixtures.assistantText("继续")))
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertEqual(try iosChatBackgroundLeaseProgress(keepAlive, runID: leaseID)?.completed, 9)
        provider.emit(IOSChatForegroundFixtures.chunk(with: IOSChatForegroundFixtures.assistantText("计划继续")))
        provider.emit(IOSChatForegroundFixtures.streamChunk(delta: IOSChatForegroundFixtures.assistantText("")))
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertEqual(try iosChatBackgroundLeaseProgress(keepAlive, runID: leaseID)?.completed, 9,
                       "Repeated text and empty chunks must not manufacture work")
        let instant = KotlinInstant.companion.fromEpochMilliseconds(epochMilliseconds: 0)
        provider.emit(IOSChatForegroundFixtures.streamChunk(delta: IOSChatForegroundFixtures.assistantMessage(parts: [
            UIMessagePart.Reasoning(reasoning: "确认目标", createdAt: instant, finishedAt: nil, metadata: nil)
        ])))
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertEqual(try iosChatBackgroundLeaseProgress(keepAlive, runID: leaseID)?.completed, 10)
        provider.emit(IOSChatForegroundFixtures.streamChunk(delta: IOSChatForegroundFixtures.assistantMessage(parts: [
            UIMessagePart.Tool(toolCallId: "phone-bg-progress", toolName: "tools_list", input: "{}", output: [],
                              approvalState: ToolApprovalState.Auto.shared, streamIndex: nil, metadata: nil)
        ])))
        provider.finishRound()
        try await waitUntil { provider.callCount == 2 }
        XCTAssertFalse(IOSChatForegroundFixtures.toolPart(toolCallId: "phone-bg-progress", in: provider.latestMessages)?.output.isEmpty ?? true)
        try await Task.sleep(for: .milliseconds(120))
        let afterTool = try XCTUnwrap(iosChatBackgroundLeaseProgress(keepAlive, runID: leaseID))
        XCTAssertEqual(afterTool.completed, 11, "The tool completed while the next model's first chunk is still blocked")
        XCTAssertEqual(afterTool.total, -1)

        phoneControl.revoke(runID: run.handoff.runId)
        XCTAssertNil(phoneControl.handoffState(runID: run.handoff.runId))
        provider.emit(IOSChatForegroundFixtures.streamChunk(delta: IOSChatForegroundFixtures.assistantText("撤销后到达")))
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertEqual(try iosChatBackgroundLeaseProgress(keepAlive, runID: leaseID)?.completed, afterTool.completed)
        XCTAssertTrue(coordinator.cancelJob(runId: run.handoff.runId))
        try await waitUntil { coordinator.activeJobCount == 0 }
        provider.emit(IOSChatForegroundFixtures.streamChunk(delta: IOSChatForegroundFixtures.assistantText("取消后到达")))
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertNil(try iosChatBackgroundLeaseProgress(keepAlive, runID: leaseID))
        XCTAssertTrue(keepAlive.activeLeaseIds.isEmpty)
    }

    func testUnclaimedBackgroundChatKeepsFourStageProgress() async throws {
        let assertions = Assertions()
        let keepAlive = assertions.keepAlive(audioEnabled: false)
        let provider = IOSChatProgressStreamingProvider()
        let coordinator = IOSChatBackgroundGenerationCoordinator(keepAlive: keepAlive, provider: provider)
        let run = try await makeRun()
        defer {
            coordinator.cancelJobs(conversationId: run.handoff.conversationId)
            try? FileManager.default.removeItem(at: run.directory)
        }
        XCTAssertNil(IOSPhoneControlController.shared.handoffState(runID: run.handoff.runId))
        start(run, on: coordinator)
        try await waitUntil { provider.callCount == 1 }
        let leaseID = try XCTUnwrap(keepAlive.activeLeaseIds.first)
        XCTAssertEqual(try iosChatBackgroundLeaseProgress(keepAlive, runID: leaseID)?.total, 4)
        XCTAssertEqual(try iosChatBackgroundLeaseProgress(keepAlive, runID: leaseID)?.completed, 1)
        provider.emit(IOSChatForegroundFixtures.streamChunk(delta: IOSChatForegroundFixtures.assistantText("回复")))
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertEqual(try iosChatBackgroundLeaseProgress(keepAlive, runID: leaseID)?.completed, 1)
        provider.finishRound()
        try await waitUntil { coordinator.activeJobCount == 0 }
        let snapshot = try await IOSDurableRunStore().snapshot(runId: run.handoff.runId)
        XCTAssertEqual(snapshot?.status, .completed)
        XCTAssertTrue(keepAlive.activeLeaseIds.isEmpty)
    }

    func testAudioOwnedChildrenSurviveShortWindowAndKeepIndependentCancellation() async throws {
        let assertions = Assertions()
        // Audio is eligible only while backgrounded. Keep the real idle-release path
        // with a short grace interval so the last lease can drain during the test.
        let keepAlive = assertions.keepAlive(audioEnabled: true, foreground: false, idleReleaseGraceNanoseconds: 40_000_000)
        let provider = Provider()
        let coordinator = IOSChatBackgroundGenerationCoordinator(keepAlive: keepAlive, provider: provider)
        let first = try await makeRun()
        let second = try await makeRun()
        defer {
            coordinator.cancelJobs(conversationId: first.handoff.conversationId)
            coordinator.cancelJobs(conversationId: second.handoff.conversationId)
            try? FileManager.default.removeItem(at: first.directory)
            try? FileManager.default.removeItem(at: second.directory)
        }
        start(first, on: coordinator)
        start(second, on: coordinator)
        try await waitUntil { await provider.hasStarted(second.handoff.params.model.modelId) }
        // 默认不提交系统 continued-processing 大横幅，只靠 UIKit 短窗 + 静默音频腿保活。
        XCTAssertEqual(assertions.submissions.count, 0)
        XCTAssertTrue(assertions.audio.isActive)
        assertions.expirations.forEach { $0() }
        XCTAssertEqual(coordinator.activeJobCount, 2)
        XCTAssertEqual(coordinator.activeSubAgentJobCount, 2)
        XCTAssertEqual(keepAlive.activeLeaseIds.count, 2)
        XCTAssertTrue(coordinator.cancelJob(runId: first.handoff.runId))
        try await waitUntil { coordinator.activeJobCount == 1 }
        XCTAssertTrue(assertions.audio.isActive, "Cancelling one child must retain the other child's audio lease")
        assertions.expirations.first?() // Stale callback cannot cancel the remaining run.
        await provider.release(second.handoff.params.model.modelId)
        try await waitUntil { coordinator.activeJobCount == 0 }
        let snapshot = try await IOSDurableRunStore().snapshot(runId: second.handoff.runId)
        XCTAssertEqual(snapshot?.status, .completed)
        XCTAssertTrue(keepAlive.activeLeaseIds.isEmpty)
        try await waitUntil { !assertions.audio.isActive }
        XCTAssertFalse(assertions.audio.isActive)
        let messages = await second.store.messages(for: second.handoff.conversationId)
        XCTAssertTrue(messages?.flatMap(\.parts).contains {
            ($0 as? UIMessagePart.Text)?.text == "finished \(second.handoff.params.model.modelId)"
        } == true)
    }

    func testUIKitExpirationTransfersApprovedPublicGoalOnceThroughUnifiedCloudTimeline() async throws {
        let assertions = Assertions()
        let keepAlive = assertions.keepAlive(audioEnabled: false, foreground: false)
        let provider = Provider()
        let recorder = IOSChatCloudContinuationTests.Recorder()
        let gateway = MacGatewayStore(defaults: try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString)),
                                      isApplicationInBackground: { true })
        let connection = MacGatewayConnection(gatewayId: "g", name: "Cloud", addrs: ["example.invalid"],
                                              port: 443, fingerprint: "fp", deviceId: "i", role: .cloud)
        gateway.configureForTesting(connection: connection,
            client: MacGatewayClient(addrs: connection.addrs, port: 443, fingerprint: "fp", token: "fixture",
                                      transport: { request, _ in try await recorder.response(for: request) }))
        let coordinator = IOSChatBackgroundGenerationCoordinator(keepAlive: keepAlive, provider: provider,
                                                                  continuationGateway: gateway)
        let run = try await makeRun(timeoutSeconds: nil, cloudObjective: "查查月球探测进展，整理一篇长文")
        defer {
            gateway.stopCloudDialoguePolling()
            coordinator.cancelJobs(conversationId: run.handoff.conversationId)
            try? FileManager.default.removeItem(at: run.directory)
        }

        let name = CrossDeviceToolNames.delegateTo
        let arguments = #"{"target":"cloud","task":"整理月球探测公开进展","ifBackgroundExpires":true}"#
        let owner = run.handoff.conversationId.toHexDashString()
        let grant = CrossDeviceEgressAuthorization(name: name, arguments: arguments, conversationId: owner,
            target: connection.gatewayId, pairingDeviceId: connection.deviceId)
        let started = await coordinator.toolLedger.recordToolCallStarted(runId: run.handoff.runId,
            toolCallId: "reserve", toolName: name, argsDigest: chatInputDigest(for: arguments), effectClass: .sideEffect)
        XCTAssertTrue(started)
        let receipt = await IOSRelayToolService.execute(name: name, arguments: arguments, conversationId: owner,
                                                        store: gateway, egressAuthorization: grant)
        let committed = await coordinator.toolLedger.recordToolCallTerminal(runId: run.handoff.runId,
            toolCallId: "reserve", outcome: "completed", resultPayload: IosToolOutputJsonBridge.shared.encode(
                parts: [UIMessagePart.Text(text: receipt, metadata: nil)]))
        XCTAssertTrue(committed)
        start(run, on: coordinator)
        try await waitUntil { await provider.hasStarted(run.handoff.params.model.modelId) }
        XCTAssertTrue(gateway.cloudDialogueSubmissions.isEmpty)
        let expire = try XCTUnwrap(assertions.expirations.first)
        expire()
        expire()
        try await waitUntil { coordinator.activeJobCount == 0 }
        let posts = await recorder.bodies
        XCTAssertEqual(posts.count, 1)
        XCTAssertEqual(posts.first?.text, "整理月球探测公开进展")
        XCTAssertEqual(posts.first?.conversationId, owner)
        XCTAssertEqual(gateway.cloudDialogueSubmissions.first?.receipt?.workItemIds, ["work"])
        XCTAssertTrue(keepAlive.activeLeaseIds.isEmpty)
        let calls = await provider.callCount
        XCTAssertEqual(calls, 1, "A cloud-owned run must never restart the local model")
    }

    func testQueuedSystemAssertionDoesNotDelayStartingChildOrFailItAtUIKitExpiration() async throws {
        let assertions = Assertions()
        let keepAlive = assertions.keepAlive(audioEnabled: false)
        let provider = Provider()
        let coordinator = IOSChatBackgroundGenerationCoordinator(keepAlive: keepAlive, provider: provider)
        let run = try await makeRun()
        defer {
            coordinator.cancelJobs(conversationId: run.handoff.conversationId)
            try? FileManager.default.removeItem(at: run.directory)
        }
        start(run, on: coordinator)
        try await waitUntil { await provider.hasStarted(run.handoff.params.model.modelId) }
        // 默认不提交系统大横幅，UIKit 短窗到期后转入前/后台可恢复暂停并继续完成。
        XCTAssertTrue(assertions.submissions.isEmpty)
        assertions.expirations.first?()
        XCTAssertEqual(coordinator.activeJobCount, 1)
        await provider.release(run.handoff.params.model.modelId)
        try await waitUntil { coordinator.activeJobCount == 0 }
        let snapshot = try await IOSDurableRunStore().snapshot(runId: run.handoff.runId)
        XCTAssertEqual(snapshot?.status, .completed)
        XCTAssertTrue(keepAlive.activeLeaseIds.isEmpty)
    }

    func testForegroundRecoveryKeepsCompletedToolRoundAndChildSystemContext() async throws {
        let assertions = Assertions()
        let keepAlive = assertions.keepAlive(audioEnabled: false, foreground: false)
        let provider = Provider(emitTool: true)
        let coordinator = IOSChatBackgroundGenerationCoordinator(keepAlive: keepAlive, provider: provider)
        let run = try await makeRun()
        defer {
            coordinator.cancelJobs(conversationId: run.handoff.conversationId)
            try? FileManager.default.removeItem(at: run.directory)
        }
        start(run, on: coordinator)
        try await waitUntil { await provider.callCount == 2 }
        assertions.expirations.first?()
        try await waitUntil { await provider.callCount == 3 }
        let keptToolResult = await provider.resumedWithToolResult
        let keptSystem = await provider.resumedWithSystemPrompt
        XCTAssertTrue(keptToolResult)
        XCTAssertTrue(keptSystem)
        await provider.release(run.handoff.params.model.modelId)
        try await waitUntil { coordinator.activeJobCount == 0 }
        let messages = await run.store.messages(for: run.handoff.conversationId)
        let tools = messages?.flatMap(\.parts).compactMap { $0 as? UIMessagePart.Tool } ?? []
        XCTAssertEqual(tools.filter { $0.toolCallId == "probe-list" && !$0.output.isEmpty }.count, 1)
        XCTAssertFalse(messages?.contains { $0.role == .system } == true)
        let snapshot = try await IOSDurableRunStore().snapshot(runId: run.handoff.runId)
        XCTAssertEqual(snapshot?.status, .completed)
    }

    func testForegroundRecoveryDoesNotReplayAnUnresolvedSideEffect() async throws {
        let assertions = Assertions()
        let keepAlive = assertions.keepAlive(audioEnabled: false, foreground: false)
        let provider = Provider()
        let coordinator = IOSChatBackgroundGenerationCoordinator(keepAlive: keepAlive, provider: provider)
        let run = try await makeRun()
        defer {
            coordinator.discardDurableResponse(runId: run.handoff.runId)
            try? FileManager.default.removeItem(at: run.directory)
        }
        start(run, on: coordinator)
        try await waitUntil { await provider.callCount == 1 }
        let started = await IOSAgentRunLedger().recordToolCallStarted(runId: run.handoff.runId,
            toolCallId: "pending-write", toolName: "workspace_file_write",
            argsDigest: "pending-write", effectClass: .sideEffect)
        XCTAssertTrue(started)
        assertions.expirations.first?()
        try await waitUntil {
            try await IOSDurableRunStore().snapshot(runId: run.handoff.runId)?.status == .outcomeUnknown
        }
        let calls = await provider.callCount
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(coordinator.activeJobCount, 0)
    }

    func testSubAgentTimeoutStopsProviderAndPersistsAnExplicitFailure() async throws {
        let assertions = Assertions()
        let keepAlive = assertions.keepAlive(audioEnabled: true)
        let provider = Provider()
        let coordinator = IOSChatBackgroundGenerationCoordinator(keepAlive: keepAlive, provider: provider)
        let run = try await makeRun(timeoutSeconds: 1)
        defer { try? FileManager.default.removeItem(at: run.directory) }
        start(run, on: coordinator)
        try await waitUntil { await provider.callCount == 1 }
        try await waitUntil { coordinator.activeJobCount == 0 }
        let snapshot = try await IOSDurableRunStore().snapshot(runId: run.handoff.runId)
        XCTAssertEqual(snapshot?.status, .failed)
        XCTAssertEqual(
            snapshot?.terminalReason,
            IOSThreadOrchestrationToolService.modelRoutingTimeoutTerminalReason
        )
        let messages = await run.store.messages(for: run.handoff.conversationId)
        XCTAssertTrue(messages?.contains { $0.toText().contains("运行时限") } == true)
        XCTAssertTrue(keepAlive.activeLeaseIds.isEmpty)
    }

    func testExplicitCancellationRetainsUnknownSideEffectGate() async throws {
        let assertions = Assertions()
        let keepAlive = assertions.keepAlive(audioEnabled: true)
        let provider = Provider()
        let coordinator = IOSChatBackgroundGenerationCoordinator(keepAlive: keepAlive, provider: provider)
        let run = try await makeRun()
        defer { try? FileManager.default.removeItem(at: run.directory) }
        start(run, on: coordinator)
        try await waitUntil { await provider.callCount == 1 }
        let started = await IOSAgentRunLedger().recordToolCallStarted(runId: run.handoff.runId,
            toolCallId: "cancelled-write", toolName: "workspace_file_write",
            argsDigest: "cancelled-write", effectClass: .sideEffect)
        XCTAssertTrue(started)
        XCTAssertTrue(coordinator.cancelJob(runId: run.handoff.runId))
        try await waitUntil { coordinator.activeJobCount == 0 }
        let snapshot = try await IOSDurableRunStore().snapshot(runId: run.handoff.runId)
        XCTAssertEqual(snapshot?.status, .outcomeUnknown)
        XCTAssertTrue(keepAlive.activeLeaseIds.isEmpty)
    }

    func testDetachedResponseLeaseExpiresIntoOneRecoverableLocalExecution() async throws {
        let assertions = Assertions()
        let keepAlive = assertions.keepAlive(audioEnabled: false, foreground: false)
        let provider = Provider()
        let coordinator = IOSChatBackgroundGenerationCoordinator(keepAlive: keepAlive, provider: provider)
        coordinator.registerRequestOverrideForTesting = { _ in true }
        let run = try await makeRun(mode: .resumeResponse, responseId: "response-with-tool")
        defer {
            coordinator.cancelJobs(conversationId: run.handoff.conversationId)
            try? FileManager.default.removeItem(at: run.directory)
        }
        start(run, on: coordinator)
        let requestId = try XCTUnwrap(coordinator.activeJobs.first { $0.value.runId == run.handoff.runId }?.key)
        let remote = try XCTUnwrap(coordinator.activeJobs[requestId])
        let tool = IOSChatForegroundFixtures.assistantMessage(parts: [
            UIMessagePart.Tool(toolCallId: "probe-list", toolName: "tools_list", input: "{}", output: [],
                               approvalState: ToolApprovalState.Auto.shared, streamIndex: nil, metadata: nil)
        ])
        XCTAssertTrue(coordinator.continueCompletedDetachedResponse(job: remote, requestId: requestId, messages: [tool]))
        try await waitUntil { await provider.callCount == 1 }
        let state = try XCTUnwrap(coordinator.activeRunStates[requestId])
        XCTAssertEqual(assertions.expirations.count, 1, "The local owner must keep the existing UIKit window")
        let expire = try XCTUnwrap(assertions.expirations.first)
        expire()
        expire()
        XCTAssertTrue(state.isExpired)
        try await waitUntil { await provider.callCount == 2 }
        XCTAssertEqual(coordinator.activeJobs[requestId]?.mode, .continueModel)
        XCTAssertEqual(coordinator.taskMap()[requestId], run.handoff.runId)
        XCTAssertEqual(assertions.expirations.count, 2)
        await provider.release(run.handoff.params.model.modelId)
        try await waitUntil { coordinator.activeJobCount == 0 }
        let terminal = try await coordinator.runStore.snapshot(runId: run.handoff.runId)
        XCTAssertEqual(terminal?.status, .completed)
        let messages = await run.store.messages(for: run.handoff.conversationId)
        let tools = messages?.flatMap(\.parts).compactMap { $0 as? UIMessagePart.Tool } ?? []
        XCTAssertEqual(tools.filter { $0.toolCallId == "probe-list" && !$0.output.isEmpty }.count, 1)
    }

    func testE5OpenAIRemoteResumeDoesNotStartAudioWhileLocalExecutionDoes() async throws {
        let assertions = Assertions()
        let keepAlive = assertions.keepAlive(audioEnabled: true, foreground: false)
        let provider = Provider()
        let coordinator = IOSChatBackgroundGenerationCoordinator(keepAlive: keepAlive, provider: provider)
        coordinator.registerRequestOverrideForTesting = { _ in true }
        let resumeRun = try await makeRun(mode: .resumeResponse, responseId: "resp_remote_e5")
        defer {
            coordinator.cancelJobs(conversationId: resumeRun.handoff.conversationId)
            try? FileManager.default.removeItem(at: resumeRun.directory)
        }
        start(resumeRun, on: coordinator)
        XCTAssertFalse(assertions.audio.isActive, "OpenAI detached remote resume must not start audio keep-alive")
        let resumeJob = try XCTUnwrap(coordinator.activeJobs.values.first { $0.runId == resumeRun.handoff.runId })
        XCTAssertFalse(IOSChatBackgroundGenerationCoordinator.allowsAudioLeg(for: resumeJob))
        let requestId = try XCTUnwrap(coordinator.activeJobs.keys.first)
        XCTAssertTrue(coordinator.continueCompletedDetachedResponse(
            job: resumeJob, requestId: requestId, messages: [IOSChatForegroundFixtures.assistantText("continue")]
        ))
        XCTAssertTrue(assertions.audio.isActive)
        await provider.release(resumeRun.handoff.params.model.modelId)
        try await waitUntil { coordinator.activeJobCount == 0 }
    }
}
