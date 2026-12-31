import XCTest
@preconcurrency import Shared
@testable import AmberMac

/// Headless scheduled runs through DesktopWorkspace with a scripted provider.
@MainActor final class RuntimeScheduledRunTests: XCTestCase {
    private final class Provider: DesktopTextProvider {
        var runs: [DesktopGeneration] = []
        var contexts: [DesktopRunContext] = []
        var messages: [[DesktopMessage]] = []
        var configurations: [DesktopProviderConfiguration] = []
        var fail = false
        var summaryReply: String?
        var summaryCount = 0
        var onStart: ((DesktopGeneration, DesktopRunContext, UUID) -> Void)?
        func start(configuration: DesktopProviderConfiguration, apiKey: String, messages: [DesktopMessage], responseID: UUID) throws -> DesktopGeneration {
            let run = DesktopGeneration()
            guard let summaryReply else { XCTFail("scheduled runs always pass a context"); return run }
            summaryCount += 1
            run.yield(.snapshot(text: summaryReply, reasoning: ""))
            run.yield(.complete)
            return run
        }
        func start(configuration: DesktopProviderConfiguration, apiKey: String, messages: [DesktopMessage],
            responseID: UUID, context: DesktopRunContext) throws -> DesktopGeneration {
            if fail { throw DesktopRuntimeError.message("provider down") }
            let run = DesktopGeneration()
            runs.append(run); contexts.append(context); self.messages.append(messages); configurations.append(configuration)
            onStart?(run, context, responseID)
            return run
        }
    }

    private func setup(_ conversations: [DesktopConversation] = []) throws
        -> (DesktopWorkspace, Provider, DesktopMemoryConversationStorage, DesktopAgentTasks) {
        let defaults = UserDefaults(suiteName: "amber.scheduled-run.\(UUID().uuidString)")!
        let settings = DesktopSettings(defaults: defaults, credentials: DesktopMemoryCredentials())
        var config = settings.selectedProvider!
        config.modelID = "test-model"
        try settings.saveProvider(config, apiKey: "test-key")
        let provider = Provider()
        let storage = DesktopMemoryConversationStorage(conversations)
        let tasks = DesktopAgentTasks(defaults: defaults)
        // Global switches on: a scheduled run must ignore them.
        tasks.toolsEnabled = false
        tasks.autoApprove = true
        tasks.autoApproveHighRisk = true
        let workspace = DesktopWorkspace(settings: settings, storage: storage, provider: provider,
            initialConversations: conversations, agentTasks: tasks)
        return (workspace, provider, storage, tasks)
    }

    private func task(_ output: DesktopScheduleOutput = .newConversation) -> DesktopScheduledTask {
        var value = DesktopScheduledTask(name: "每日汇总", prompt: "汇总新文件", schedule: .daily(hour: 9, minute: 0))
        value.output = output
        value.approval.allowedTools = ["workspace_file_list"]
        return value
    }

    private func waitForRun(_ provider: Provider, count: Int = 1) async {
        let deadline = Date().addingTimeInterval(2)
        while provider.runs.count < count, deadline.timeIntervalSince(Date()) > 0 { await Task.yield() }
    }

    func testNewConversationRunUsesTaskPolicyAndLeavesComposerAlone() async throws {
        let existing = DesktopConversation(title: "我的对话")
        let (workspace, provider, storage, _) = try setup([existing])
        workspace.draft = "未发送的草稿"
        let scheduled = task()
        let running = Task { await workspace.runScheduled(scheduled, scheduledFor: Date(timeIntervalSince1970: 1)) }
        await waitForRun(provider)
        let run = try XCTUnwrap(provider.runs.first)
        let context = try XCTUnwrap(provider.contexts.first)
        XCTAssertEqual(context.approvalPolicy, DesktopApprovalPolicy(autoApproveOrdinary: false, autoApproveHighRisk: false,
            allowedTools: ["workspace_file_list"], deniesOutsideAllowList: true))
        XCTAssertTrue(context.toolsEnabled, "task's own tool switch, not the global one")
        XCTAssertTrue(workspace.scheduledRunConversationIDs.contains(context.conversationID))
        XCTAssertFalse(workspace.isGenerating, "the composer's generation slot stays free")
        let sentPrompt = try XCTUnwrap(provider.messages[0].last?.text)
        XCTAssertTrue(sentPrompt.contains("<current_time>"))
        XCTAssertTrue(sentPrompt.hasSuffix("汇总新文件"))

        run.yield(.snapshot(text: "汇总完成", reasoning: ""))
        run.yield(.complete)
        let record = await running.value
        _ = await workspace.flush()

        XCTAssertEqual(record.status, .completed, record.error ?? "")
        XCTAssertEqual(record.scheduledFor, Date(timeIntervalSince1970: 1))
        XCTAssertNotNil(record.finishedAt)
        XCTAssertEqual(record.conversationID, context.conversationID)
        XCTAssertEqual(workspace.selectedID, existing.id)
        XCTAssertEqual(workspace.draft, "未发送的草稿")
        XCTAssertTrue(workspace.scheduledRunConversationIDs.isEmpty)
        let saved = try XCTUnwrap(storage.values.first { $0.id == context.conversationID })
        XCTAssertTrue(saved.title.hasPrefix("⏱ 每日汇总 · "), saved.title)
        XCTAssertEqual(saved.messages.map(\.role), [.user, .assistant])
        XCTAssertEqual(saved.messages.last?.text, "汇总完成")
        XCTAssertEqual(saved.messages.last?.state, .complete)
    }

    func testAppendRunWritesAfterExistingHistoryAndBlocksComposerMeanwhile() async throws {
        let target = DesktopConversation(title: "日报", messages: [
            DesktopMessage(role: .user, text: "昨天"), DesktopMessage(role: .assistant, text: "昨天的汇总")])
        let (workspace, provider, storage, _) = try setup([target])
        let running = Task { await workspace.runScheduled(self.task(.appendTo(target.id))) }
        await waitForRun(provider)
        workspace.draft = "插话"
        workspace.send()
        XCTAssertEqual(workspace.draft, "插话", "the composer cannot write into a conversation a scheduled run owns")
        XCTAssertNotNil(workspace.errorMessage)

        let toolTurn = DesktopMessage(role: .assistant, text: "列目录")
        let final = DesktopMessage(role: .assistant, text: "今天的汇总")
        provider.runs[0].yield(.transcript([toolTurn, final]))
        provider.runs[0].yield(.complete)
        let record = await running.value
        _ = await workspace.flush()

        XCTAssertEqual(record.status, .completed)
        let saved = try XCTUnwrap(storage.values.first { $0.id == target.id })
        XCTAssertEqual(saved.messages.map(\.text), ["昨天", "昨天的汇总", "汇总新文件", "列目录", "今天的汇总"])
        XCTAssertEqual(saved.messages.last?.state, .complete)
        XCTAssertEqual(saved.title, "日报")
    }

    func testProviderFailureAndDeletedTargetBecomeFailedRecords() async throws {
        let (workspace, provider, _, _) = try setup()
        provider.fail = true
        let failed = await workspace.runScheduled(task())
        XCTAssertEqual(failed.status, .failed)
        XCTAssertTrue(failed.error?.contains("provider down") == true, failed.error ?? "")
        XCTAssertTrue(workspace.scheduledRunConversationIDs.isEmpty)

        let missing = await workspace.runScheduled(task(.appendTo(UUID())))
        XCTAssertEqual(missing.status, .failed)
        XCTAssertNil(missing.conversationID)

        provider.fail = false
        let running = Task { await workspace.runScheduled(self.task()) }
        await waitForRun(provider)
        provider.runs[0].yield(.failed("模型报错"))
        let record = await running.value
        XCTAssertEqual(record.status, .failed)
        XCTAssertEqual(record.error, "模型报错")
    }

    func testCancelScheduledRunsStopsTheRun() async throws {
        let (workspace, provider, storage, _) = try setup()
        let running = Task { await workspace.runScheduled(self.task()) }
        await waitForRun(provider)
        workspace.cancelScheduledRuns()
        let record = await running.value
        _ = await workspace.flush()
        XCTAssertEqual(record.status, .failed)
        XCTAssertEqual(record.error, "运行已取消。")
        XCTAssertEqual(storage.values.first?.messages.last?.state, .cancelled)
    }

    func testUnansweredApprovalPastTimeoutFailsTheRun() async throws {
        let (workspace, provider, _, tasks) = try setup()
        await tasks.waitUntilLoaded()
        var now = Date()
        // Stand in for the agent engine: open a run, ask for approval, then wait like DesktopAgentProvider does.
        provider.onStart = { run, context, _ in
            Task { @MainActor in
                do {
                    let id = try await tasks.begin(conversationID: context.conversationID, title: "写文件", cancel: { run.cancel() })
                    try await tasks.requestApproval(runID: id, approval: DesktopToolApproval(id: "call-1",
                        name: "workspace_file_write", arguments: "{}", reason: "写入"))
                    let allowed = await tasks.awaitDecision(runID: id, toolID: "call-1")
                    XCTAssertFalse(allowed)
                    await tasks.finish(id, status: .cancelled)
                } catch {
                    XCTFail("Unexpected error in approval simulation: \(error)")
                }
            }
        }
        var scheduled = task()
        scheduled.approval.approvalTimeoutHours = 1
        let running = Task { await workspace.runScheduled(scheduled, clock: { now }, approvalPollInterval: .milliseconds(10)) }
        await waitForRun(provider)
        let deadline = Date().addingTimeInterval(2)
        while !tasks.records.contains(where: { $0.status == .waiting }), deadline.timeIntervalSince(Date()) > 0 { await Task.yield() }
        XCTAssertTrue(tasks.records.contains { $0.status == .waiting })
        // Still inside the window: nothing happens.
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(tasks.records.contains { $0.status == .waiting })
        now = now.addingTimeInterval(3601)
        let record = await running.value
        XCTAssertEqual(record.status, .failed)
        XCTAssertTrue(record.error?.contains("审批等待超过 1 小时") == true, record.error ?? "")
        XCTAssertNotNil(record.agentRunID)
    }

    func testPinnedModelIsUsedAndMissingModelFails() async throws {
        let (workspace, provider, _, _) = try setup()
        var scheduled = task()
        scheduled.modelID = UUID()
        let missing = await workspace.runScheduled(scheduled)
        XCTAssertEqual(missing.status, .failed)
        XCTAssertTrue(missing.error?.contains("模型已删除或停用") == true)
        XCTAssertTrue(provider.runs.isEmpty)
        XCTAssertTrue(workspace.summaries.isEmpty, "a run that never started leaves no empty conversation behind")

        let model = try XCTUnwrap(workspace.settings.selectedProvider?.selectedModel)
        scheduled.modelID = model.id
        let running = Task { await workspace.runScheduled(scheduled) }
        await waitForRun(provider)
        XCTAssertEqual(provider.configurations.first?.selectedModel?.id, model.id)
        provider.runs[0].yield(.complete)
        _ = await running.value
    }

    func testTaskPolicyDeniesOutsideAllowListOnlyForUnattendedRuns() {
        let policy = DesktopUnattendedApproval(autoApproveOrdinary: true, allowedTools: ["workspace_file_list"]).policy
        XCTAssertTrue(policy.denies("workspace_file_write"))
        XCTAssertFalse(policy.denies("workspace_file_list"))
        XCTAssertFalse(DesktopUnattendedApproval().policy.denies("terminal_exec"), "no allow-list = nothing refused outright")
        let conversational = DesktopApprovalPolicy(autoApproveOrdinary: true, autoApproveHighRisk: false, allowedTools: ["a"])
        XCTAssertFalse(conversational.denies("b"), "a conversation still asks instead of refusing")
        let tasks = DesktopAgentTasks(defaults: UserDefaults(suiteName: "amber.scheduled-policy.\(UUID().uuidString)")!)
        tasks.autoApprove = true
        tasks.autoApproveHighRisk = true
        XCTAssertFalse(tasks.autoApproves("workspace_file_write", policy: DesktopUnattendedApproval().policy))
        XCTAssertFalse(tasks.autoApproves("terminal_exec", policy: DesktopUnattendedApproval(autoApproveOrdinary: true).policy))
    }
}

extension RuntimeScheduledRunTests {
    private var cardArguments: String {
        #"{"nodes":[{"id":"root","type":"Stack","children":["headline"]},{"id":"headline","type":"Text","bind":"/data/focus"}],"data":{"focus":"今天休假"},"fallback":"**今天休假**"}"#
    }

    private func cardTurn(_ run: ScheduledCardRun, input: String) throws -> DesktopMessage {
        let outcome = DesktopGenUIWave2Runtime.executeRenderNativeUITool(arguments: input, toolCallID: "native",
            sourceMessageID: "assistant", enabled: true, arbiter: nil, scheduled: run)
        guard case .filledParts(let output) = outcome else { throw ScheduledCardEdit.Invalid() }
        let bridge = DesktopProviderBridge.shared
        let call = try bridge.toolInvocation(callId: "native", name: "render_native_ui", arguments: input)
        let tool = try XCTUnwrap(call.parts.first as? UIMessagePart.Tool)
        let part = PromptTranscript.shared.doCopyTool(tool: tool, input: input, output: output)
        let message = UIMessage(id: call.id, role: call.role, parts: [part], annotations: call.annotations,
            createdAt: call.createdAt, finishedAt: nil, modelId: nil, usage: nil, translation: nil)
        let candidate = try bridge.projectMessages(messages: [DesktopEngineTranscript.history(message)])
        let unconfirmed = try XCTUnwrap(DesktopJSON.decode([DesktopMessage].self, from: candidate).first)
        XCTAssertNil(unconfirmed.scheduledReceipt(for: run))
        let terminal = try XCTUnwrap(ScheduledCardReceipt.terminalTurn(message))
        let json = try bridge.projectMessages(messages: [DesktopEngineTranscript.history(terminal.message)])
        let projected = try XCTUnwrap(DesktopJSON.decode([DesktopMessage].self, from: json).first)
        XCTAssertNotNil(projected.scheduledReceipt(for: run))
        XCTAssertNil(projected.tools.first?.genUiSurfaceJSON)
        return projected
    }

    func testTemplateRoundTripThroughSchedulerAndCanonicalHistory() async throws {
        let target = DesktopConversation(title: "晨报")
        let (workspace, provider, storage, _) = try setup([target])
        workspace.settings.intelligentUIEnabled = true
        workspace.settings.genUISemanticGenerationEnabled = true
        let scheduler = DesktopScheduler(store: DesktopScheduleStore(directory: nil),
            defaults: UserDefaults(suiteName: UUID().uuidString)!,
            runner: { [unowned workspace] task, slot in await workspace.runScheduled(task, scheduledFor: slot) },
            timerEnabled: false)
        workspace.scheduler = scheduler
        var a = task(.appendTo(target.id))
        a.approval.allowedTools = nil
        let b = task()
        await scheduler.save(task: a)
        await scheduler.save(task: b)
        let next = scheduler.tasks.first?.nextRunAt
        XCTAssertNil(scheduler.runNow(a.id))
        await waitForRun(provider)
        let first = try XCTUnwrap(provider.contexts.first?.genUIPolicy.scheduledCard)
        XCTAssertEqual(first.runID, scheduler.tasks.first?.lastRun?.id.uuidString)
        let reply = DesktopMessage(role: .assistant, text: "**今天休假**")
        provider.runs[0].yield(.transcript([try cardTurn(first, input: cardArguments), reply]))
        provider.runs[0].yield(.complete)
        await scheduler.flush()
        let saved = try XCTUnwrap(scheduler.tasks.first)
        XCTAssertEqual(saved.lastRun?.resultMessageID, reply.id)
        XCTAssertEqual(saved.uiTemplateRevision, 1)
        XCTAssertNil(scheduler.tasks.last?.uiTemplate)
        let list = try await DesktopScheduleTools.perform("schedule_list", arguments: [:], scheduler: scheduler)
        XCTAssertFalse(list.contains("nodes"))
        XCTAssertTrue(list.contains("has_ui_template"))
        let detail = try await workspace.manageExtendedData(domain: "schedule", action: "get", arguments: ["id":a.id.uuidString])
        XCTAssertNotNil((detail["ui_template"] as? [String: Any])?["nodes"])
        XCTAssertNil(scheduler.runNow(a.id))
        await waitForRun(provider, count: 2)
        let second = try XCTUnwrap(provider.contexts.last?.genUIPolicy.scheduledCard)
        XCTAssertTrue(second.guidance.contains("focus"))
        XCTAssertFalse(second.guidance.contains("headline"))
        XCTAssertFalse(second.schema.contains("nodes"))
        XCTAssertFalse(provider.messages.last?.contains(where: { $0.text.contains("今天休假") }) ?? true)
        _ = try await DesktopScheduleTools.perform("schedule_update", arguments: ["id":a.id.uuidString, "reset_ui_template":true], scheduler: scheduler)
        XCTAssertEqual(scheduler.tasks.first?.nextRunAt, next)
        let turn = try cardTurn(second, input: #"{"data":{"focus":"今天开会"},"fallback":"今天开会"}"#)
        provider.runs[1].yield(.transcript([turn, DesktopMessage(role: .assistant, text: "今天开会")]))
        provider.runs[1].yield(.complete)
        await scheduler.flush()
        _ = await workspace.flush()
        XCTAssertEqual(scheduler.tasks.first?.uiTemplateRevision, 2)
        XCTAssertNil(scheduler.tasks.first?.uiTemplate)
        let history = try XCTUnwrap(storage.values.first { $0.id == target.id })
        let restored = try JSONDecoder().decode(DesktopConversation.self, from: JSONEncoder().encode(history))
        XCTAssertEqual(restored.messages.compactMap { $0.scheduledSurface?.data["focus"] }, [.string("今天休假"),.string("今天开会")])
        XCTAssertEqual(restored.messages.last?.orderedDisplayBlocks().count, 1)
        XCTAssertNil(scheduler.runNow(a.id))
        await waitForRun(provider, count: 3)
        let stale = try XCTUnwrap(provider.contexts.last?.genUIPolicy.scheduledCard)
        _ = try await DesktopScheduleTools.perform("schedule_update", arguments: ["id":a.id.uuidString, "ui_template_disabled":true], scheduler: scheduler)
        provider.runs[2].yield(.transcript([try cardTurn(stale, input: cardArguments), DesktopMessage(role: .assistant, text: "休假")]))
        provider.runs[2].yield(.complete)
        await scheduler.flush()
        XCTAssertNil(scheduler.tasks.first?.uiTemplate)
        XCTAssertEqual(scheduler.tasks.first?.uiTemplateDisabled, true)
        XCTAssertEqual(scheduler.tasks.first?.uiTemplateRevision, 3)
    }

    func testSilentAndFailedScheduledRunNeverPublishCandidate() async throws {
        let (workspace, provider, _, _) = try setup()
        workspace.settings.intelligentUIEnabled = true
        workspace.settings.genUISemanticGenerationEnabled = true
        for index in 0..<2 {
            var scheduled = task()
            scheduled.approval.allowedTools = ["render_native_ui"]
            let job = Task { await workspace.runScheduled(scheduled) }
            await waitForRun(provider, count: index + 1)
            let run = try XCTUnwrap(provider.contexts.last?.genUIPolicy.scheduledCard)
            let text = index == 0 ? "[WATCH_SILENT] 无更新" : "未完成"
            provider.runs[index].yield(.transcript([try cardTurn(run, input: cardArguments), DesktopMessage(role: .assistant, text: text)]))
            provider.runs[index].yield(index == 0 ? .complete : .failed("失去连接"))
            let record = await job.value
            if index == 0 { XCTAssertEqual(record.noteworthy, false) } else { XCTAssertEqual(record.status, .failed) }
            XCTAssertTrue(workspace.conversations.flatMap(\.messages).allSatisfy { $0.scheduledSurface == nil })
        }
    }

    func testFrozenTemplateExcludesUnloadedCheckpointAndInteractiveGuidance() async throws {
        let target = DesktopConversation(title: "汇总")
        let (workspace, provider, _, _) = try setup([target])
        workspace.settings.intelligentUIEnabled = true
        workspace.settings.genUISemanticGenerationEnabled = true
        let checkpoint = DesktopCompactCheckpoint(coveredMessageIDs: [UUID()], handoff: "yesterday-739")
        await workspace.insights.waitUntilLoaded(target.id)
        try await workspace.insights.restoreRecord(JSONEncoder().encode(["compacts": [checkpoint]]), for: target.id)
        workspace.insights.unloadedPrefixIDs[target.id] = checkpoint.coveredMessageIDs
        var scheduled = task(.appendTo(target.id))
        scheduled.prompt = "请输出交互表单"
        scheduled.uiTemplate = try XCTUnwrap(ScheduledCardTemplate.validate([
            "nodes": .array([.object(["id":.string("root"), "type":.string("Text"), "bind":.string("/data/focus")])])
        ]))
        let input = [DesktopMessage(role: .user, text: scheduled.prompt)]
        XCTAssertEqual(workspace.insights.projectTopic(input, conversationID: target.id).checkpointID, checkpoint.id)
        for index in 0...1 {
            if index == 1 { scheduled.toolsEnabled = false; scheduled.approval.allowedTools = nil }
            let current = scheduled
            let job = Task { await workspace.runScheduled(current) }
            await waitForRun(provider, count: index + 1)
            let policy = try XCTUnwrap(provider.contexts.last?.genUIPolicy)
            XCTAssertFalse(policy.semanticGeneration)
            XCTAssertEqual(policy.scheduledCard?.enabled, false)
            for version in [DesktopPromptRendererVersion.v1, .v2] {
                let messages = try workspace.requestMessages(input, conversationID: target.id, historyIsCurrentTopic: true,
                    configuration: XCTUnwrap(workspace.settings.selectedProvider), toolsEnabled: scheduled.toolsEnabled,
                    interactiveToolsAllowed: false, genUIPolicy: policy, rendererVersion: version)
                let request = messages.map(\.text).joined()
                XCTAssertFalse(request.contains("yesterday-739"))
                XCTAssertFalse(request.contains(IOSIntelligentUIProtocol.capabilityPrompt))
                XCTAssertTrue(request.contains(scheduled.prompt))
            }
            provider.runs[index].yield(.snapshot(text: "```task-ui\n{}\n```", reasoning: ""))
            provider.runs[index].yield(.complete)
            let result = await job.value
            XCTAssertEqual(result.status, .completed)
            XCTAssertEqual(workspace.conversations.first?.messages.last?.hasScheduledCard, true)
            XCTAssertNil(workspace.conversations.first?.messages.last?.scheduledSurface)
        }
    }

    func testSummaryAndLaunchCadenceGateAutoAdoption() async throws {
        for once in [false, true] {
            let (workspace, provider, _, _) = try setup()
            workspace.settings.intelligentUIEnabled = true
            workspace.settings.genUISemanticGenerationEnabled = true
            let config = try XCTUnwrap(workspace.settings.selectedProvider)
            provider.summaryReply = once ? #"{"summary":"有变化","noteworthy":true}"# : #"{"summary":"无变化","noteworthy":false}"#
            workspace.boardWriter = DesktopBoardWriter(provider: provider) { (config, "test") }
            let scheduler = DesktopScheduler(store: DesktopScheduleStore(directory: nil),
                defaults: UserDefaults(suiteName: UUID().uuidString)!,
                runner: { [unowned workspace] task, slot in await workspace.runScheduled(task, scheduledFor: slot) },
                timerEnabled: false)
            workspace.scheduler = scheduler
            var plan = task()
            plan.approval.allowedTools = nil
            if once { plan.schedule = .once(Date().addingTimeInterval(3600)) }
            await scheduler.save(task: plan)
            XCTAssertNil(scheduler.runNow(plan.id))
            await waitForRun(provider)
            let run = try XCTUnwrap(provider.contexts.first?.genUIPolicy.scheduledCard)
            if once {
                plan.schedule = .daily(hour: 10, minute: 0)
                await scheduler.save(task: plan)
            }
            provider.runs[0].yield(.transcript([try cardTurn(run, input: cardArguments), DesktopMessage(role: .assistant, text: "结论")]))
            provider.runs[0].yield(.complete)
            await scheduler.flush()
            XCTAssertEqual(provider.runs.count, 1)
            XCTAssertEqual(provider.summaryCount, 1)
            XCTAssertEqual(scheduler.tasks.first?.lastRun?.noteworthy, once)
            XCTAssertNil(scheduler.tasks.first?.uiTemplate)
            XCTAssertNotNil(workspace.conversations.first?.messages.last?.scheduledSurface)
        }
    }

    func testInvalidAndLegacyLayouts() throws {
        let a = task()
        var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(a)) as? [String: Any])
        legacy["uiTemplateRevision"] = nil
        legacy["uiTemplateDisabled"] = nil
        let old = try JSONDecoder().decode(DesktopScheduledTask.self, from: JSONSerialization.data(withJSONObject: legacy))
        XCTAssertEqual(old, a)
        let run = ScheduledCardRun(taskID: a.id.uuidString, runID: "run", owner: a, enabled: true)
        for type in ["Form","Button","Unknown","Image","WebView","ActionBar","Toggle"] {
            XCTAssertNil(run.seal(cardArguments.replacingOccurrences(of: "Text", with: type), messageID: "m", callID: "c"))
        }
        XCTAssertNil(run.seal(cardArguments.replacingOccurrences(of: #""bind""#, with: #""text":"昨天","bind""#), messageID: "m", callID: "c"))
        for count in [9, 65] {
            let ids = ["root"] + (1..<count).map { "n\($0)" }
            var nodes = (0..<(count - 1)).map { ["type":"Stack","id":ids[$0],"children":[ids[$0 + 1]]] as [String: Any] }
            nodes.append(["type":"Text","id":ids.last!,"bind":"/data/value"])
            XCTAssertThrowsError(try ScheduledCardEdit.parse(["ui_template":["nodes":nodes]]))
        }
    }
}
