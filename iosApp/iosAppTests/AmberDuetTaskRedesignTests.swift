import XCTest
import SwiftUI
import UIKit
@preconcurrency import Shared
@testable import iosApp

@MainActor
final class AmberDuetTaskRedesignTests: XCTestCase {

    private func withTaskProjectionStores(_ body: (MacGatewayStore, IOSAdvancedTaskStore, IOSSubAgentActivityStore, IOSWakeTaskStore, AmberHubStore) throws -> Void) throws {
        let suite = "TaskOwnership.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let tasks = IOSAdvancedTaskStore(userDefaults: defaults)
        let activity = IOSSubAgentActivityStore(tasks: tasks, defaults: defaults, loadRuns: { [] })
        try body(MacGatewayStore(defaults: defaults), tasks, activity,
                 IOSWakeTaskStore(fileURL: directory.appendingPathComponent("wake.json")),
                 AmberHubStore(defaults: defaults))
    }

    func testTaskArchiveProjectionKeepsMarkdownAndIntentionalJSON() throws {
        let body = "# 检查结果\n\n- **通过**\n\n```json\n{\"answer\":42}\n```"
        let archive = "# Settlement Report · work:one\n- TaskKey: hidden-key\n- Title: hidden-title\n- Outcome: completed\n\n## Summary\n" + body
        XCTAssertEqual(AmberUnifiedTaskBuilder.userFacingResultMarkdown(from: body), body)
        let intentionalJSON = #"{"answer":42,"taskKey":"user-output"}"#
        XCTAssertEqual(AmberUnifiedTaskBuilder.userFacingResultMarkdown(from: intentionalJSON), intentionalJSON)
        let ordinaryReport = "# 用户报告\n- TaskKey: 用户有意输出\n## Summary\n正文"
        XCTAssertEqual(AmberUnifiedTaskBuilder.userFacingResultMarkdown(from: ordinaryReport), ordinaryReport)
        try withTaskProjectionStores { gateway, tasks, activity, wake, hub in
            _ = tasks.startTask(id: "archive", kind: .remoteCommand, title: "检查", objective: "检查")
            _ = tasks.updateTask(id: "archive", status: .completed, resultSummary: archive)
            let groups = AmberUnifiedTaskBuilder.buildTasks(gateway: gateway, subAgentStore: activity,
                taskStore: tasks, wakeStore: wake, hubStore: hub)
            let item = try XCTUnwrap(groups.recent.first { $0.id == "exec:archive" })
            XCTAssertEqual(item.rawResultMarkdown, body, "preview/copy must receive the user report without archive metadata")
            XCTAssertEqual(AmberTaskDeliverablePreviewContent(item: item).cleanedMarkdownBody, body)
            XCTAssertEqual(item.deliverableBullets, ["通过"])
            XCTAssertEqual(tasks.task(id: "archive")?.resultSummary, archive, "stored report stays lossless")
            XCTAssertEqual(AmberUnifiedTaskBuilder.extractDeliverableSummary(from: body).bullets, ["通过"])
        }
    }

    func testTaskIdentityKeepsSameTitleAcrossOwnersAndExecutions() throws {
        try withTaskProjectionStores { gateway, tasks, activity, wake, hub in
            for id in ["first", "second"] {
                _ = tasks.startTask(id: id, kind: .remoteCommand, title: "同名任务", objective: "独立执行")
            }
            let sub = tasks.startTask(id: "child", kind: .subAgent, title: "同名任务", objective: "独立子任务")
            activity.reconcile([try XCTUnwrap(IOSSubAgentActivityStore.activity(sub))])
            let now = Date()
            gateway.cloudTasks = ["cloud-one", "cloud-two"].map { id in
                MacGatewayCloudTaskRecord(gatewayId: "gateway", deviceId: "device",
                    request: .init(requestId: id, text: "独立请求", title: "同名任务"),
                    createdAt: now, updatedAt: now)
            }
            gateway.cloudTasks.append(try XCTUnwrap(gateway.cloudTasks.first))
            let groups = AmberUnifiedTaskBuilder.buildTasks(gateway: gateway, subAgentStore: activity,
                taskStore: tasks, wakeStore: wake, hubStore: hub)
            XCTAssertEqual(groups.needsAttention.count, 2, "same request identity is represented once")
            XCTAssertEqual(Set(groups.running.map(\.id)), ["exec:first", "exec:second", "subagent:\(try XCTUnwrap(activity.items.first).id)"])
            XCTAssertEqual(Set(groups.needsAttention.map(\.id)), ["cloud:cloud-one", "cloud:cloud-two"])
            XCTAssertEqual(groups.activeCount, 3)
        }
    }

    func testDecisionClassificationRejectsNegationCodeAndStructuredFalse() throws {
        for text in ["无需等待拍板，已完成。", "不需要拍板。", "无需你拍板", "No needs_decision required.", "[待拍板] 无需再确认。",
                     "```json\n{\"needs_decision\": false}\n```", "~~~json\n{\"needs_decision\":true}\n~~~",
                     "{\"needs_decision\":false}", "````markdown\n```text\n[待拍板] 示例\n```\n````"] {
            XCTAssertFalse(AmberUnifiedTaskBuilder.extractDeliverableSummary(from: text).needsDecision, text)
        }
        XCTAssertTrue(AmberUnifiedTaskBuilder.extractDeliverableSummary(from: "[待拍板] 选择 A 还是 B？").needsDecision)
        try withTaskProjectionStores { gateway, tasks, activity, wake, hub in
            _ = tasks.startTask(id: "decided", kind: .remoteCommand, title: "已决策", objective: "检查")
            _ = tasks.updateTask(id: "decided", status: .completed, resultSummary: "[待拍板] 历史问题？",
                                 metadata: ["needs_decision": "false"])
            _ = tasks.startTask(id: "pending", kind: .remoteCommand, title: "待决策", objective: "检查")
            _ = tasks.updateTask(id: "pending", status: .completed, resultSummary: "方案已完成。",
                                 metadata: ["needs_decision": "true", "decision_prompt": "选择哪一个？"])
            let structuredFalse = #"{"structured_summary":{"needs_user_decision":false,"formatted_summary":"[待拍板] 历史问题？"}}"#
            let workItem = MacGatewayCloudWorkItem(id: "work-decided", agentId: "main", title: "云端已决策",
                state: .completed, progress: "[待拍板] 历史进度", updatedAtMs: 1800000000000)
            gateway.cloudTasks = [.init(gatewayId: "gateway", deviceId: "device",
                request: .init(requestId: "cloud-decided", text: "检查"), workItemId: workItem.id,
                detail: .init(workItem: workItem, brief: "检查", sessionArchived: true, resultMarkdown: structuredFalse),
                createdAt: Date(), updatedAt: Date())]
            let child = tasks.startTask(id: "child-decided", kind: .subAgent, title: "子代理已决策", objective: "检查")
            _ = tasks.updateTask(id: child.id, status: .completed, resultSummary: structuredFalse)
            var projection = try XCTUnwrap(IOSSubAgentActivityStore.activity(try XCTUnwrap(tasks.task(id: child.id))))
            projection.statusDetail = "[待拍板] 历史进度"
            activity.reconcile([projection])
            let groups = AmberUnifiedTaskBuilder.buildTasks(gateway: gateway, subAgentStore: activity,
                taskStore: tasks, wakeStore: wake, hubStore: hub)
            XCTAssertTrue(groups.recent.contains { $0.id == "cloud:cloud-decided" })
            XCTAssertTrue(groups.recent.contains { $0.id == "subagent:\(projection.id)" })
            XCTAssertTrue(groups.recent.contains { $0.id == "exec:decided" })
            XCTAssertEqual(groups.needsAttention.map(\.id), ["exec:pending"])
            XCTAssertEqual(groups.needsAttention.first?.decisionPrompt, "选择哪一个？")
        }
    }

    func testStructuredDigestDoesNotPromoteNegationOrCodeToDecisionFacts() throws {
        for text in ["已完成。\n不需要你拍板。", "已完成。\n```text\n需要你拍板\n```",
                     "已完成。\n~~~text\n需要您决定\n~~~", "已完成。\n````text\n```text\n请拍板\n```\n````",
                     #"{"summary":"完成","needs_decision":false,"decision_prompt":"历史问题"}"#] {
            let digest = try XCTUnwrap(IOSSubAgentOutputProjection.structuredDigest(from: text))
            XCTAssertFalse(digest.needsUserDecision, text)
        }
        XCTAssertTrue(try XCTUnwrap(IOSSubAgentOutputProjection.structuredDigest(from: "已完成。\n请拍板：选择 A 还是 B？")).needsUserDecision)
        XCTAssertTrue(try XCTUnwrap(IOSSubAgentOutputProjection.structuredDigest(from: "[待拍板] 选择 A 还是 B？")).needsUserDecision)
        XCTAssertFalse(try XCTUnwrap(IOSSubAgentOutputProjection.structuredDigest(from: "[待拍板] 无需再确认。")).needsUserDecision)
        try withTaskProjectionStores { gateway, tasks, activity, wake, hub in
            _ = tasks.startTask(id: "checkpoint-transition", kind: .subAgent, title: "阶段确认", objective: "检查")
            for (text, expectedAttention) in [("[待拍板] 选择 A 还是 B？", true), ("不需要你拍板，已经完成。", false)] {
                let record = try XCTUnwrap(IOSSubAgentOutputProjection.syncTaskResultSummary(in: tasks,
                    taskId: "checkpoint-transition", rawText: text, status: .completed))
                activity.reconcile([try XCTUnwrap(IOSSubAgentActivityStore.activity(record))])
                let groups = AmberUnifiedTaskBuilder.buildTasks(gateway: gateway, subAgentStore: activity,
                    taskStore: tasks, wakeStore: wake, hubStore: hub)
                XCTAssertEqual(groups.needsAttention.count, expectedAttention ? 1 : 0, text)
                XCTAssertEqual(groups.recent.count, expectedAttention ? 0 : 1, text)
            }
        }
    }

    private func makeReasoning(_ text: String, finished: Bool = true, seconds: Int64 = 5) -> UIMessagePart.Reasoning {
        let start = KotlinInstant.companion.fromEpochMilliseconds(epochMilliseconds: 1_700_000_000_000)
        let end = finished
            ? KotlinInstant.companion.fromEpochMilliseconds(epochMilliseconds: 1_700_000_000_000 + seconds * 1_000)
            : nil
        return UIMessagePart.Reasoning(reasoning: text, createdAt: start, finishedAt: end, metadata: nil)
    }

    private func makeTool(
        id: String, name: String, input: String = "{}", outputJSON: String? = nil,
        approval: ToolApprovalState = ToolApprovalState.Auto.shared
    ) -> UIMessagePart.Tool {
        let outputs: [UIMessagePart] = outputJSON.map { [UIMessagePart.Text(text: $0, metadata: nil)] } ?? []
        return UIMessagePart.Tool(toolCallId: id, toolName: name, input: input, output: outputs,
            approvalState: approval, streamIndex: nil, metadata: nil)
    }

    private func makeAssistantMessage(parts: [UIMessagePart], finished: Bool = true) -> UIMessage {
        UIMessage(id: KotlinUuid.companion.random(), role: MessageRole.assistant, parts: parts,
            annotations: [], createdAt: chatNowLocalDateTime(),
            finishedAt: finished ? chatNowLocalDateTime() : nil,
            modelId: nil, usage: nil, translation: nil)
    }

    func testUnknownToolOutcomeCacheTracksExactOutputSnapshot() {
        func tool(_ texts: [String]) -> UIMessagePart.Tool {
            UIMessagePart.Tool(toolCallId: "same-call", toolName: "search_web", input: "{}",
                output: texts.map { UIMessagePart.Text(text: $0, metadata: nil) },
                approvalState: ToolApprovalState.Auto.shared, streamIndex: nil, metadata: nil)
        }
        func state(_ tool: UIMessagePart.Tool) -> ChatTaskRollupState {
            ChatTaskStreamGrouping.computeRollupState(tools: [tool], steps: [ChatToolStepModel(tool: tool)],
                                                     reasonings: [], isGeneratingTail: false)
        }
        let unknown = tool([#"{"status": "#, #""UNKNOWN"}"#])
        guard case .needsAttention = state(unknown) else { return XCTFail("split unknown output must stay visible") }
        guard case .needsAttention = state(unknown) else { return XCTFail("cached unknown output must stay visible") }
        XCTAssertEqual(state(tool([#"{"status":"completed"}"#])), .completed(stepCount: 1))
        XCTAssertEqual(state(tool([#"{"status":"unknown"}"#, #"{"status":"completed"}"#])),
                       .completed(stepCount: 1), "two separate JSON documents are not one joined JSON result")
    }

    func testToolStepCacheTracksSameCallStatusReplacements() {
        let cache = ChatTaskToolStepCache()
        let snapshots = [
            makeTool(id: "same-call", name: "terminal_execute"),
            makeTool(id: "same-call", name: "terminal_execute", outputJSON: #"{"ok":true,"status":"completed","stdout":"done"}"#),
            makeTool(id: "same-call", name: "terminal_execute", outputJSON: #"{"ok":false,"status":"failed","error":"denied"}"#)
        ]
        for tool in snapshots {
            cache.prepare(tools: [tool], languageKey: "test")
            let expected = ChatToolStepModel(tool: tool)
            for _ in 0..<2 {
                let actual = cache.step(for: tool)
                XCTAssertEqual(actual.state, expected.state)
                XCTAssertEqual(actual.title, expected.title)
                XCTAssertEqual(actual.detail, expected.detail)
            }
        }
    }

    func testTaskCountCacheMatchesFullProjectionAcrossStreamingAndBackfills() {
        let cache = ChatTaskCountCache()
        let failed = makeAssistantMessage(parts: [makeTool(
            id: "failed", name: "search_web", outputJSON: #"{"ok":false,"error":"unavailable"}"#
        )])
        let running = makeAssistantMessage(parts: [makeTool(id: "running", name: "search_web")], finished: false)
        var messages = [failed, UIMessage.companion.user(prompt: "继续"), running]

        func fullCounts(_ messages: [UIMessage], generating: Bool) -> ChatTaskCountCache.Counts {
            let lastID = messages.last.map(ChatMessageProjector.messageId(for:))
            var counts = ChatTaskCountCache.Counts()
            for message in messages where message.role == MessageRole.assistant {
                let id = ChatMessageProjector.messageId(for: message)
                let segments = ChatTaskStreamGrouping.segments(
                    for: message, messageID: id, isGeneratingTail: generating && id == lastID
                )
                for case .taskGroup(let group) in segments where group.hasTools {
                    if group.rollupState.isLive { counts.active += 1 }
                    if group.rollupState.isFailureOrNeedsUser { counts.needsAttention += 1 }
                }
            }
            return counts
        }

        func check(_ generating: Bool) {
            XCTAssertEqual(cache.counts(messages: messages, isGenerationActive: generating),
                           fullCounts(messages, generating: generating))
        }

        check(true)
        XCTAssertEqual(cache.counts(messages: messages, isGenerationActive: true),
                       ChatTaskCountCache.Counts(active: 1, needsAttention: 1))
        check(false)
        messages[0] = UIMessage(id: failed.id, role: failed.role, parts: [makeTool(
            id: "failed", name: "search_web", outputJSON: #"{"ok":true,"status":"completed"}"#
        )], annotations: [], createdAt: failed.createdAt, finishedAt: failed.finishedAt,
            modelId: nil, usage: nil, translation: nil)
        check(true)
        XCTAssertEqual(cache.counts(messages: messages, isGenerationActive: true).needsAttention, 0)
        messages.removeFirst()
        check(true)
        (running.parts[0] as? UIMessagePart.Tool)?.metadata = [:]
        check(true)

        let history = (0..<120).map { index in
            makeAssistantMessage(parts: (0..<4).map { toolIndex in
                makeTool(id: "\(index)-\(toolIndex)", name: "search_web",
                         outputJSON: #"{"ok":true,"status":"completed"}"#)
            })
        }
        let liveID = KotlinUuid.companion.random()
        let liveTool = makeTool(id: "live", name: "search_web")
        let createdAt = chatNowLocalDateTime()
        func frame(_ index: Int) -> [UIMessage] {
            history + [UIMessage(id: liveID, role: MessageRole.assistant,
                parts: [liveTool, UIMessagePart.Text(text: "回复 \(index)", metadata: nil)],
                annotations: [], createdAt: createdAt, finishedAt: nil, modelId: nil, usage: nil, translation: nil)]
        }
        let frames = (0..<20).map(frame)
        _ = fullCounts(frames[0], generating: true)
        let baselineStart = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        let expected = frames.map { fullCounts($0, generating: true) }
        let baseline = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - baselineStart
        let warmedCache = ChatTaskCountCache()
        _ = warmedCache.counts(messages: frames[0], isGenerationActive: true)
        let cachedStart = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        let actual = frames.map { warmedCache.counts(messages: $0, isGenerationActive: true) }
        let cached = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - cachedStart
        XCTAssertEqual(actual, expected)
        print("[PERF-TASK-COUNTS] history=120 tools=480 updates=20 full=\(Double(baseline) / 1_000_000)ms cached=\(Double(cached) / 1_000_000)ms")
    }

    func testTaskCountCacheEvictsEntriesFromReplacedHistory() {
        let cache = ChatTaskCountCache()
        let first = makeAssistantMessage(parts: [makeTool(id: "old", name: "search_web")])
        _ = cache.counts(messages: [first], isGenerationActive: false)
        XCTAssertEqual(cache.cachedEntryCountForTesting, 1)

        let replacement = makeAssistantMessage(parts: [makeTool(id: "new", name: "search_web")])
        _ = cache.counts(messages: [replacement], isGenerationActive: false)
        XCTAssertEqual(cache.cachedEntryCountForTesting, 1)
    }

    /// Regression test for `IMG_2604.PNG`:
    /// 4x `ssh_profile_create` failures interleaved with 4x `Reasoning` pills and followed by 1x `ssh_profile_list`
    /// success + assistant text must collapse into ONE `ChatTaskRunSegment` whose rollup is `.needsAttention`
    /// (never disguised as `.completed`).
    func testRepeatedSSHProfileFailuresFollowedByListSuccessSurfaceAsNeedsAttention() throws {
        let failOutput = #"{"ok":false,"status":"failed","error":"SSH 私钥格式校验未通过"}"#
        let listOutput = #"{"ok":true,"status":"completed","profiles":[]}"#
        let message = makeAssistantMessage(parts: [
            makeReasoning("分析跳板机与目标机参数", seconds: 5),
            makeTool(id: "ssh-1", name: "ssh_profile_create", input: #"{"name":"JumpHost"}"#, outputJSON: failOutput),
            makeReasoning("重试参数组合 2", seconds: 3),
            makeTool(id: "ssh-2", name: "ssh_profile_create", input: #"{"name":"JumpHost"}"#, outputJSON: failOutput),
            makeReasoning("重试参数组合 3", seconds: 6),
            makeTool(id: "ssh-3", name: "ssh_profile_create", input: #"{"name":"ProdServer"}"#, outputJSON: failOutput),
            makeReasoning("重试参数组合 4", seconds: 1),
            makeTool(id: "ssh-4", name: "ssh_profile_create", input: #"{"name":"ProdServer"}"#, outputJSON: failOutput),
            makeTool(id: "ssh-5", name: "ssh_profile_list", input: "{}", outputJSON: listOutput),
            UIMessagePart.Text(text: "我已经尝试为您配置两个 SSH Profile（跳板机与目标服务器），但新建操作均未生效，请点击上方任务卡片查看具体失败原因。", metadata: nil)
        ])

        let segments = ChatTaskStreamGrouping.segments(
            for: message,
            messageID: ChatMessageProjector.messageId(for: message),
            isGeneratingTail: false
        )

        XCTAssertEqual(segments.count, 2, "4x thinking + 5x tool calls collapse into 1 taskGroup segment + 1 text segment")
        guard case .taskGroup(let taskSegment) = segments[0] else {
            return XCTFail("Expected first segment to be .taskGroup")
        }
        XCTAssertEqual(taskSegment.tools.count, 5)
        XCTAssertEqual(taskSegment.reasonings.count, 4)

        guard case .needsAttention(let failedCount, let totalCount, let failedToolTitle, let reason) = taskSegment.rollupState else {
            return XCTFail("Expected .needsAttention rollup state, got \(taskSegment.rollupState)")
        }
        XCTAssertEqual(failedCount, 4, "All 4 unrecovered ssh_profile_create failures must be counted")
        XCTAssertEqual(totalCount, 5)
        XCTAssertTrue(failedToolTitle.contains("SSH"), "Failed tool title should identify SSH Profile: \(failedToolTitle)")
        XCTAssertNotNil(reason)
        XCTAssertTrue(taskSegment.rollupState.isFailureOrNeedsUser)
    }

    func testStandaloneCompletedReasoningBeforeTextIsHiddenFromDefaultStream() {
        let message = makeAssistantMessage(parts: [
            makeReasoning("内部思考 5 秒，不需要倾倒给用户", finished: true, seconds: 5),
            UIMessagePart.Text(text: "直接给你结论：我们可以先收敛主入口。", metadata: nil)
        ])

        let segments = ChatTaskStreamGrouping.segments(
            for: message,
            messageID: ChatMessageProjector.messageId(for: message),
            isGeneratingTail: false
        )

        XCTAssertEqual(segments.count, 1, "Completed standalone reasoning before text is hidden from default stream")
        if case .text(_, _, let textPart) = segments[0] {
            XCTAssertTrue(textPart.text.contains("直接给你结论"))
        } else {
            XCTFail("Expected only .text segment")
        }
    }

    func testLiveThinkingAndActiveToolSurfaceAsWorking() {
        let message = makeAssistantMessage(parts: [
            makeReasoning("正在规划训练流程", finished: false),
            makeTool(id: "work-1", name: "subagent_dispatch", input: #"{"name":"VideoTrainer","prompt":"训一个只看变化的视频小模型"}"#, outputJSON: nil)
        ], finished: false)

        let segments = ChatTaskStreamGrouping.segments(
            for: message,
            messageID: ChatMessageProjector.messageId(for: message),
            isGeneratingTail: true
        )

        XCTAssertEqual(segments.count, 1)
        guard case .taskGroup(let group) = segments[0] else {
            return XCTFail("Expected .taskGroup")
        }
        XCTAssertTrue(group.rollupState.isLive)
        XCTAssertEqual(group.rollupState.statusBadgeText, "进行中")
        XCTAssertEqual(group.inlineStatusBadgeText, "云端运行中")
        XCTAssertEqual(group.headline, "训一个只看变化的视频小模型")
        XCTAssertFalse(group.rollupState.isFailureOrNeedsUser, "Working inline card defaults to single-line without failure callout")
    }

    func testBackgroundHandoffPreservesRequestIdAndDraftAcrossUncertainRetries() {
        var state = ChatComposerLocalState()
        let failedTask = AmberUnifiedTaskItem(
            id: "ssh-fail-1",
            title: "配置 SSH 跳板机与目标机",
            subtitle: "私钥校验未通过 · 本机",
            statusText: "4 次失败",
            actionButtonTitle: "补充密钥",
            phase: .needsAttention,
            ownership: .delegated,
            hubId: "hub-amber-core",
            source: .cloudTask("ssh-fail-1")
        )

        state.enterBackgroundHandoffMode(followupTask: failedTask)
        XCTAssertTrue(state.isBackgroundHandoffMode)
        XCTAssertEqual(state.handoffFollowupTask?.id, "ssh-fail-1")

        let prompt = "帮忙并行核对岚山竹林路线，并把视频闪烁检测模型挂到云端跑"
        let firstReqId = state.prepareHandoffRequestId(
            for: prompt,
            target: .cloud,
            hubId: "hub-kyoto-trip",
            followupTaskId: failedTask.id
        )

        state.markHandoffSubmissionFailed("云端网络抖动，结果未确认")
        XCTAssertTrue(state.handoffNeedsRetry)
        XCTAssertTrue(state.isBackgroundHandoffMode)

        // Retrying the exact same prompt/target/hub/followup must reuse the same requestId
        let retryReqId = state.prepareHandoffRequestId(
            for: prompt,
            target: .cloud,
            hubId: "hub-kyoto-trip",
            followupTaskId: failedTask.id
        )
        XCTAssertEqual(firstReqId, retryReqId, "Uncertain retry must preserve requestId to prevent duplicate jobs")

        // Changing the prompt generates a new requestId
        let changedReqId = state.prepareHandoffRequestId(
            for: prompt + "（加上夜间样本）",
            target: .cloud,
            hubId: "hub-kyoto-trip",
            followupTaskId: failedTask.id
        )
        XCTAssertNotEqual(firstReqId, changedReqId)

        state.completeHandoffSubmission()
        XCTAssertFalse(state.isBackgroundHandoffMode)
        XCTAssertFalse(state.handoffNeedsRetry)
        XCTAssertNil(state.activeHandoffRequestId)
    }

    private static func applyPreviewFixtures(to store: AmberHubStore) {
        let previewHubs: [AmberHubItem] = [
            AmberHubItem(
                id: "hub-kyoto-trip",
                title: "京都旅行",
                thesis: "步行路线与伴手礼清单",
                template: .general,
                memoryPolicy: .sharedWithGlobal,
                pinnedSupertags: ["#京都", "#步行路线"],
                memoryCountHint: 12,
                statusSummaryOverride: "12 条记忆 · 2 项任务"
            ),
            AmberHubItem(
                id: "hub-amber-core",
                title: "机房视觉检测",
                thesis: "四端架构与云端任务协同",
                template: .coding,
                memoryPolicy: .sharedWithGlobal,
                pinnedSupertags: ["#Amber", "#iOS"],
                documentCountHint: 3,
                statusSummaryOverride: "3 份资料 · 1 项云端运行中"
            ),
            AmberHubItem(
                id: "hub-research-ash-city",
                title: "研究 · 雾港手记",
                thesis: "田野设定与章节大纲",
                template: .research,
                memoryPolicy: .hubIsolated,
                pinnedSupertags: ["#研究", "#设定"],
                documentCountHint: 4,
                statusSummaryOverride: "独立记忆 · 第 4 节草稿"
            )
        ]
        let previewCollections: [AmberSmartCollectionItem] = [
            AmberSmartCollectionItem(
                id: "sc-ssh-ops",
                title: "SSH 运维",
                primaryTag: "#ops/ssh",
                itemCount: 4,
                conversationIds: [],
                memoryCount: 6,
                digest: "跳板机与私钥配置",
                template: .coding,
                promotionSuggested: true
            ),
            AmberSmartCollectionItem(
                id: "sc-camera-compare",
                title: "摄影器材对比",
                primaryTag: "#gear/camera",
                itemCount: 3,
                conversationIds: [],
                memoryCount: 4,
                digest: "轻便定焦镜头选型",
                template: .general,
                promotionSuggested: false
            )
        ]
        store.replaceForPreview(
            hubs: previewHubs,
            activeHubId: "hub-kyoto-trip",
            collections: previewCollections
        )
    }

    func testHubStoreSmartCollectionPromotionAndUnifiedTaskGrouping() throws {
        let suite = "AmberHubStoreTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }

        // Production store starts empty with zero fabricated hubs or collections
        let hubStore = AmberHubStore(defaults: defaults)
        XCTAssertTrue(hubStore.hubs.isEmpty, "Production AmberHubStore must start empty without fake data")
        XCTAssertTrue(hubStore.smartCollections.isEmpty, "Production AmberHubStore must start empty without fake collections")
        XCTAssertNil(hubStore.activeHub)
        XCTAssertNil(hubStore.smartCollectionsSummaryText)

        // Apply preview fixtures explicitly for testing promotion & grouping
        Self.applyPreviewFixtures(to: hubStore)
        XCTAssertEqual(hubStore.hubs.count, 3)
        XCTAssertEqual(hubStore.smartCollections.count, 2)
        XCTAssertEqual(hubStore.activeHub?.title, "京都旅行")
        XCTAssertEqual(hubStore.smartCollectionsSummaryText, "SSH 运维 (4) 等 2 项")

        // Promote a Smart Collection to a formal Hub
        let promoted = try XCTUnwrap(hubStore.promoteSmartCollectionToHub("sc-ssh-ops", memoryPolicy: .hubIsolated))
        XCTAssertEqual(promoted.title, "SSH 运维")
        XCTAssertEqual(promoted.memoryPolicy, .hubIsolated)
        XCTAssertEqual(hubStore.hubs.count, 4)
        XCTAssertEqual(hubStore.smartCollections.count, 1)

        // An ordinary multi-tool assistant turn must contribute nothing to the
        // task panel: those steps stay as the conversation's own progress line.
        let failOutput = #"{"ok":false,"status":"failed","error":"私钥校验未通过"}"#
        let doneOutput = #"{"ok":true,"status":"completed","summary":"完成"}"#
        let failMsg = makeAssistantMessage(parts: [
            makeTool(id: "ssh-1", name: "ssh_profile_create", outputJSON: failOutput),
            makeTool(id: "ssh-2", name: "ssh_profile_create", outputJSON: failOutput),
            makeTool(id: "ssh-3", name: "ssh_profile_create", outputJSON: failOutput),
            makeTool(id: "ssh-4", name: "ssh_profile_create", outputJSON: failOutput)
        ])
        let runningMsg = makeAssistantMessage(parts: [
            makeTool(id: "train-1", name: "subagent_dispatch", input: #"{"prompt":"训练视频闪烁检测模型"}"#, outputJSON: nil)
        ], finished: false)
        let doneMsg = makeAssistantMessage(parts: [
            makeTool(id: "check-1", name: "terminal_execute", input: #"{"command":"echo ok"}"#, outputJSON: doneOutput)
        ])

        let inChatSegments = [
            ChatTaskStreamGrouping.segments(for: failMsg, messageID: "m1", isGeneratingTail: false),
            ChatTaskStreamGrouping.segments(for: runningMsg, messageID: "m2", isGeneratingTail: true),
            ChatTaskStreamGrouping.segments(for: doneMsg, messageID: "m3", isGeneratingTail: false)
        ].flatMap { $0 }.compactMap { seg -> ChatTaskRunSegment? in
            if case .taskGroup(let g) = seg { return g }
            return nil
        }
        XCTAssertEqual(inChatSegments.count, 3, "the stream still groups tool runs for the inline progress line")

        let tasksStore = IOSAdvancedTaskStore(userDefaults: defaults)
        let subAgentStore = IOSSubAgentActivityStore(
            tasks: tasksStore,
            defaults: defaults,
            launchedAt: Date(),
            loadRuns: { [] }
        )

        let emptyGroups = AmberUnifiedTaskBuilder.buildTasks(
            gateway: MacGatewayStore.shared,
            subAgentStore: subAgentStore,
            taskStore: tasksStore,
            wakeStore: IOSWakeTaskStore(fileURL: directory.appendingPathComponent("wake-empty.json")),
            hubStore: hubStore
        )
        XCTAssertTrue(emptyGroups.isEmpty,
                      "tool calls that only exist in the transcript must not become task cards")

        // A real durable background execution does appear, with its own status.
        let record = tasksStore.startTask(
            kind: .subAgent,
            title: "训练视频闪烁检测模型",
            objective: "帧差特征 + 时序轻量网络",
            metadata: ["source_conversation_id": "hub-amber-core"]
        )
        subAgentStore.reconcile(subAgentStore.items + [try XCTUnwrap(IOSSubAgentActivityStore.activity(record))])
        let withRun = AmberUnifiedTaskBuilder.buildTasks(
            gateway: MacGatewayStore.shared,
            subAgentStore: subAgentStore,
            taskStore: tasksStore,
            wakeStore: IOSWakeTaskStore(fileURL: directory.appendingPathComponent("wake-empty.json")),
            hubStore: hubStore
        )
        XCTAssertEqual(withRun.running.count, 1)
        XCTAssertEqual(withRun.running.first?.title, "训练视频闪烁检测模型")
        XCTAssertEqual(withRun.running.first?.ownership, .backgroundRun)
        XCTAssertEqual(withRun.running.first?.statusBadgeText, "运行中")
    }

    /// Scheduled and monitoring work is its own honest group, and a stored result
    /// is the only thing that may be shown as a conclusion. Nothing is invented.
    func testScheduledWakeTasksFormTheirOwnGroupAndNeverFakeProgress() async throws {
        let suite = "AmberWakeTaskGrouping.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }

        let hubStore = AmberHubStore(defaults: defaults)
        let tasksStore = IOSAdvancedTaskStore(userDefaults: defaults)
        let subAgentStore = IOSSubAgentActivityStore(
            tasks: tasksStore,
            defaults: defaults,
            launchedAt: Date(),
            loadRuns: { [] }
        )
        let conversationID = UUID().uuidString.lowercased()
        let wakeStore = IOSWakeTaskStore(fileURL: directory.appendingPathComponent("wake.json"))
        _ = try wakeStore.schedule(
            conversationID: conversationID,
            sourceRunID: "run-source",
            origin: IOSWakeOrigin(userMessageID: "msg-1", userText: "盯一下岚山小火车余票"),
            title: "盯岚山小火车余票",
            prompt: "查询余票并汇报",
            fireAt: Date().addingTimeInterval(3_600),
            event: nil,
            requiresForeground: false,
            requestID: "req-1"
        )

        let groups = AmberUnifiedTaskBuilder.buildTasks(
            gateway: MacGatewayStore.shared,
            subAgentStore: subAgentStore,
            taskStore: tasksStore,
            wakeStore: wakeStore,
            hubStore: hubStore
        )
        XCTAssertEqual(groups.scheduled.count, 1)
        XCTAssertEqual(groups.running.count, 0, "a plan that has not fired is not running work")
        let row = try XCTUnwrap(groups.scheduled.first)
        XCTAssertEqual(row.ownership, .scheduledMonitor)
        XCTAssertEqual(row.statusText, "等待触发")
        XCTAssertNil(row.resultText, "no conclusion exists before the task has run")
        XCTAssertEqual(row.destination,
                       .wakeConversation(conversationId: conversationID),
                       "tapping opens the conversation that will actually run the task")
        XCTAssertNotNil(row.nextRunAt)
    }

    /// Renders and exports high-resolution PNG screenshots for the 3 required Duet states
    /// (Main Chat, Task Working with parallel composer, Task Completed / SSH Failure Rollup)
    /// across Light, Dark, and Narrow 375pt viewports.
    func testRenderDuetRedesignPreviewScreenshots() async throws {
        let suite = "AmberDuetPreviews.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }

        let conversations = IOSConversationStore(baseDirectory: directory, subagentConversationIDsProvider: { [] })
        await conversations.bootstrap()

        let settings = SettingsStore(userDefaults: defaults)
        settings.apiKey = "sk-duet-preview"
        let sharedSettings = IOSSharedSettingsStore(userDefaults: defaults)
        let provider = IosSettingsMutations.shared.buildOpenAIProvider(
            name: "Amber Cloud", apiKey: "sk-duet-preview", baseUrl: "https://example.invalid/v1",
            modelName: "Claude Opus 4.7", modelId: "claude-opus-4-7"
        )
        let addedProvider = sharedSettings.addProvider(provider)
        let model = try XCTUnwrap(addedProvider.models.first { $0.type == ModelType.chat })
        sharedSettings.setCurrentChatModelId(model.id.toHexDashString())

        let viewModel = ChatViewModel(settingsStore: settings, sharedSettings: sharedSettings)
        viewModel.conversationStore = conversations

        let dao = IosDatabaseFactory.shared.createDatabase(
            atFilePath: directory.appendingPathComponent("runs.db").path
        ).agentRuntimeDao()
        let center = ConversationActivityCenter(conversationStore: conversations, dao: dao, startedAt: .distantPast)
        let tasks = IOSAdvancedTaskStore(userDefaults: defaults)
        let activityStore = IOSSubAgentActivityStore(
            tasks: tasks,
            defaults: defaults,
            launchedAt: Date(),
            loadRuns: { [] }
        )
        let router = RouterPath()

        let outDir = URL(fileURLWithPath: "/tmp/amber-duet-previews", isDirectory: true)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        let parityDir = URL(
            fileURLWithPath: "/Users/arquiel/.synara/userdata/project-context/0f3f2134-3ef9-4137-8b75-6d1496ff94d1/library/design/ios-redesign-visual-parity",
            isDirectory: true
        )
        try? FileManager.default.createDirectory(at: parityDir, withIntermediateDirectories: true)

        if let warmEditorial = AmberArquielThemePresets.all.first(where: { $0.id == "arquiel-warm-editorial" }) {
            try? AmberThemeRuntime.shared.apply(warmEditorial)
        }

        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousKey = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previousKey?.makeKey()
        }

        func capture<V: View>(
            _ name: String,
            style: UIUserInterfaceStyle = .light,
            width: CGFloat = 393,
            height: CGFloat = 832,
            dimStatusBar: Bool = false,
            @ViewBuilder content: () -> V
        ) async throws {
            window.overrideUserInterfaceStyle = style
            window.frame = CGRect(x: 0, y: 0, width: width, height: height)
            let root = ZStack(alignment: .top) {
                content()
                    .environment(center)
                    .environment(conversations)
                    .environment(router)
                    .environment(\.locale, Locale(identifier: "zh_Hans"))
                    .environment(\.dynamicTypeSize, .large)

                HStack {
                    Text("14:05")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(AmberTheme.foreground.opacity(dimStatusBar ? 0.38 : 1.0))
                    Spacer()
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Color.black.opacity(dimStatusBar ? 0.55 : 0.88))
                        .frame(width: 96, height: 25)
                    Spacer()
                    HStack(spacing: 5) {
                        Image(systemName: "wifi")
                        Image(systemName: "battery.100")
                    }
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(AmberTheme.foreground.opacity(dimStatusBar ? 0.38 : 1.0))
                }
                .padding(.horizontal, 26)
                .padding(.top, 12)
                .padding(.bottom, 6)
                .ignoresSafeArea(edges: .top)
                .allowsHitTesting(false)
            }
            let host = UIHostingController(rootView: root)
            window.rootViewController = host
            window.makeKeyAndVisible()
            window.layoutIfNeeded()
            host.additionalSafeAreaInsets = UIEdgeInsets(
                top: 43 - window.safeAreaInsets.top,
                left: 0,
                bottom: -window.safeAreaInsets.bottom,
                right: 0
            )
            try await Task.sleep(for: .milliseconds(550))
            window.layoutIfNeeded()
            let fmt = UIGraphicsImageRendererFormat()
            fmt.scale = 2.0
            let image = UIGraphicsImageRenderer(bounds: window.bounds, format: fmt).image { _ in
                _ = window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
            }
            let pngData = try XCTUnwrap(image.pngData())
            let fileURL = outDir.appendingPathComponent("\(name).png")
            try pngData.write(to: fileURL, options: .atomic)
            try? pngData.write(to: parityDir.appendingPathComponent("\(name).png"), options: .atomic)
            print("DUET_PREVIEW_SAVED \(fileURL.path)")
        }

        // 1A. Warm Empty State (fixing IMG_2603.PNG)
        let emptyId = try XCTUnwrap(conversations.currentConversation?.id)
        await conversations.renameConversation(id: emptyId, title: "Amber")
        viewModel.reloadFromStore(reason: .conversationSwitch)
        try await capture("duet-1-empty-main-chat-light") {
            NavigationStack {
                ChatView(settingsStore: settings, sharedSettings: sharedSettings, viewModel: viewModel, activityStore: activityStore)
            }
        }

        // 1B. State 1: Main Chat (主对话 — Duet Clean Conversation without Thinking/Tool Clutter)
        let mainChatMessages: [UIMessage] = [
            UIMessage.companion.user(prompt: "下周我要去京都出差四天，前两天在乌丸御池附近开会，后两天想找安静、适合步行的路线，顺便带点不落俗套的伴手礼。"),
            makeAssistantMessage(parts: [
                makeReasoning("用户去京都四天：前两天乌丸御池商务，后两天偏爱安静步行与质感伴手礼。", finished: true, seconds: 4),
                UIMessagePart.Text(
                    text: """
                    前两天住在乌丸御池很方便，步行就能去**新风馆**或**三条通**的老建筑街区透透气，傍晚适合去鸭川二条大桥附近散步。

                    后两天如果想避开人潮，推荐两条安静的步行线：
                    1. **哲学之道北段 → 法然院 → 真如堂**：林木幽静，青苔庭院极美，几乎没有旅行团。
                    2. **大德寺塔头群（高桐院 / 龙源院）→ 今宫神社**：枯山水尺度克制，出东门还能尝一串百年烤麻薯。

                    **伴手礼建议**：
                    - **一保堂茶铺（寺町本店）**：罐装玉露或玄米茶，包装素雅耐放。
                    - **鸠居堂**：线香与和纸便签，轻便有质感。
                    """,
                    metadata: nil
                )
            ])
        ]
        _ = await conversations.save(messages: mainChatMessages, to: emptyId)
        await conversations.renameConversation(id: emptyId, title: "京都四日步行与伴手礼")
        viewModel.reloadFromStore(reason: .conversationSwitch)
        try await capture("duet-1-main-chat-light") {
            NavigationStack {
                ChatView(settingsStore: settings, sharedSettings: sharedSettings, viewModel: viewModel, activityStore: activityStore)
            }
        }
        try await capture("duet-1-main-chat-dark", style: .dark) {
            NavigationStack {
                ChatView(settingsStore: settings, sharedSettings: sharedSettings, viewModel: viewModel, activityStore: activityStore)
            }
        }

        // 2. State 2: Task Working (任务进行中 + 用户可随时继续输入追加指令)
        let workingMessages: [UIMessage] = [
            UIMessage.companion.user(prompt: "帮我训一个“只看变化”的视频小模型，用来检测机房指示灯闪烁异常，同时我跟你聊聊数据集怎么洗。"),
            makeAssistantMessage(parts: [
                makeReasoning("先委派后台任务启动帧差/时序小模型训练管线，再回答数据集清洗方案。", finished: true, seconds: 3),
                makeTool(
                    id: "subagent-video-1",
                    name: "subagent_dispatch",
                    input: #"{"name":"VideoTrainer","prompt":"训一个“只看变化”的视频小模型"}"#,
                    outputJSON: nil
                ),
                UIMessagePart.Text(
                    text: """
                    我已经把**训一个“只看变化”的视频小模型**交由后台任务推进（正在准备帧差特征与时序轻量网络）。

                    任务运行期间我们可以直接聊数据清洗：
                    - **静止帧剔除**：机房监控 90% 以上时间无变化，先按帧间 L1 差分阈值滤掉静止片段，能省下约 85% 的训练开销。
                    - **光照抖动增广**：对相邻帧做轻微色温与曝光扰动，防止开关灯被误判为设备故障。
                    """,
                    metadata: nil
                )
            ], finished: false)
        ]
        _ = await conversations.save(messages: workingMessages, to: emptyId)
        await conversations.renameConversation(id: emptyId, title: "视频变化小模型与数据清洗")
        viewModel.reloadFromStore(reason: .conversationSwitch)
        viewModel.inputText = "顺便把反光噪点也加进负样本里"
        try await capture("duet-2-task-working-light") {
            NavigationStack {
                ChatView(settingsStore: settings, sharedSettings: sharedSettings, viewModel: viewModel, activityStore: activityStore)
            }
        }
        try await capture("duet-2-task-working-narrow375", width: 375, height: 812) {
            NavigationStack {
                ChatView(settingsStore: settings, sharedSettings: sharedSettings, viewModel: viewModel, activityStore: activityStore)
            }
        }

        // 3. State 3: Task Result & SSH Failure Rollup (任务结果与异常显式汇总 — 修复 IMG_2604.PNG)
        viewModel.inputText = ""
        let failOutput = #"{"ok":false,"status":"failed","error":"SSH 私钥格式校验未通过"}"#
        let listOutput = #"{"ok":true,"status":"completed","profiles":[]}"#
        let doneOutput = #"{"ok":true,"status":"completed","summary":"已生成跳板机与目标机配置模板"}"#
        let resultMessages: [UIMessage] = [
            UIMessage.companion.user(prompt: "帮我配置 SSH 跳板机与目标服务器 Profile，并生成连接自检清单。"),
            makeAssistantMessage(parts: [
                makeReasoning("尝试创建跳板机 SSH Profile", seconds: 5),
                makeTool(id: "ssh-1", name: "ssh_profile_create", input: #"{"name":"JumpHost"}"#, outputJSON: failOutput),
                makeReasoning("重试参数 2", seconds: 3),
                makeTool(id: "ssh-2", name: "ssh_profile_create", input: #"{"name":"JumpHost"}"#, outputJSON: failOutput),
                makeReasoning("重试参数 3", seconds: 6),
                makeTool(id: "ssh-3", name: "ssh_profile_create", input: #"{"name":"TargetProd"}"#, outputJSON: failOutput),
                makeReasoning("重试参数 4", seconds: 1),
                makeTool(id: "ssh-4", name: "ssh_profile_create", input: #"{"name":"TargetProd"}"#, outputJSON: failOutput),
                makeTool(id: "ssh-5", name: "ssh_profile_list", input: "{}", outputJSON: listOutput),
                UIMessagePart.Text(
                    text: """
                    我已经为您整理了跳板机（`JumpHost`）与目标服务器（`TargetProd`）的配置参数：

                    - **跳板机 (JumpHost)**：`jump.example.com:22`
                    - **目标服务器 (TargetProd)**：`10.0.14.88:22`（通过 `JumpHost` 转发）

                    > **需你处理**：上方任务卡显示 **新建 SSH Profile 连续 4 次失败**（SSH 私钥格式校验未通过），配置尚未写入系统钥匙串。轻点任务卡片可查看诊断详情或补充密钥后重试。
                    """,
                    metadata: nil
                )
            ]),
            UIMessage.companion.user(prompt: "先帮我跑一下跳板机连通性预检脚本。"),
            makeAssistantMessage(parts: [
                makeReasoning("执行连通性预检", seconds: 2),
                makeTool(id: "check-1", name: "terminal_execute", input: #"{"command":"nc -zv jump.example.com 22"}"#, outputJSON: doneOutput),
                UIMessagePart.Text(
                    text: "连通性预检已完成：`jump.example.com:22` 端口可达，握手指纹正常。",
                    metadata: nil
                )
            ])
        ]
        _ = await conversations.save(messages: resultMessages, to: emptyId)
        await conversations.renameConversation(id: emptyId, title: "SSH 跳板配置")
        viewModel.reloadFromStore(reason: .conversationSwitch)
        try await capture("duet-3-task-result-ssh-failure-light") {
            NavigationStack {
                ChatView(settingsStore: settings, sharedSettings: sharedSettings, viewModel: viewModel, activityStore: activityStore)
            }
        }
        try await capture("duet-3-task-result-ssh-failure-dark", style: .dark) {
            NavigationStack {
                ChatView(settingsStore: settings, sharedSettings: sharedSettings, viewModel: viewModel, activityStore: activityStore)
            }
        }

        // 4. Canonical Argon 01–04 Screens + Theme Compatibility Captures
        UserDefaults.standard.set(1.0, forKey: IOSDisplayPreferenceKeys.fontScale)
        UserDefaults.standard.set(IOSChatFont.default.rawValue, forKey: IOSDisplayPreferenceKeys.chatFont)
        let failSSHMsg = makeAssistantMessage(parts: [
            makeTool(id: "ssh-a1", name: "ssh_profile_create", input: #"{"name":"JumpHost"}"#, outputJSON: failOutput),
            makeTool(id: "ssh-a2", name: "ssh_profile_create", input: #"{"name":"JumpHost"}"#, outputJSON: failOutput),
            makeTool(id: "ssh-a3", name: "ssh_profile_create", input: #"{"name":"TargetProd"}"#, outputJSON: failOutput),
            makeTool(id: "ssh-a4", name: "ssh_profile_create", input: #"{"name":"TargetProd"}"#, outputJSON: failOutput)
        ])
        let doneRouteMsg = makeAssistantMessage(parts: [
            makeTool(id: "route-done-1", name: "web_search", input: #"{"query":"京都大德寺步行路线"}"#, outputJSON: doneOutput)
        ])
        let timeoutRouteMsg = makeAssistantMessage(parts: [
            makeTool(id: "route-timeout-1", name: "web_search", input: #"{"query":"岚山小火车实时余票"}"#, outputJSON: #"{"ok":true,"status":"completed","timedOut":true}"#)
        ])
        let argonChatMessages: [UIMessage] = [
            UIMessage.companion.user(prompt: "帮我后台跑机房视频闪烁检测模型；同时聊聊大德寺下午怎么逛最清静。"),
            makeAssistantMessage(parts: [
                makeTool(
                    id: "cloud-video-1",
                    name: "subagent_dispatch",
                    input: #"{"name":"CloudTrainer","prompt":"训练视频闪烁检测模型"}"#,
                    outputJSON: nil
                ),
                UIMessagePart.Text(
                    text: """
                    模型训练已交由云端后台推进。大德寺下午慢走建议只挑两座塔头：

                    - 14:00 龙源院与高桐院：看最小巧壶庭「东滴壶」与枫竹参道。
                    - 15:30 出东门今宫神社茶屋尝烤麻薯，顺路逛紫野器皿小店。
                    """,
                    metadata: nil
                )
            ], finished: false)
        ]
        await viewModel.startNewConversation()
        let argonId = try XCTUnwrap(conversations.currentConversation?.id)
        _ = await conversations.save(messages: argonChatMessages, to: argonId)
        await conversations.renameConversation(id: argonId, title: "京都旅行")
        Self.applyPreviewFixtures(to: AmberHubStore.shared)
        defer {
            AmberHubStore.shared.replaceForPreview(hubs: [], activeHubId: nil, collections: [])
        }
        AmberHubStore.shared.selectHub("hub-kyoto-trip")
        viewModel.reloadFromStore(reason: .conversationSwitch)
        viewModel.inputText = ""

        // Screen 01: Main Chat (Single-line inline task + breathing whitespace)
        try await capture("ios-argon-01-main-chat-sim") {
            NavigationStack {
                ChatView(settingsStore: settings, sharedSettings: sharedSettings, viewModel: viewModel, activityStore: activityStore)
            }
        }
        try await capture("ios-argon-01-main-chat-dark-sim", style: .dark) {
            NavigationStack {
                ChatView(settingsStore: settings, sharedSettings: sharedSettings, viewModel: viewModel, activityStore: activityStore)
            }
        }

        // Theme compatibility capture: Takram Moss
        let runtime = AmberThemeRuntime.shared
        let savedTheme = AmberThemePackTransfer.document(from: runtime)
        if let mossPreset = AmberArquielThemePresets.all.first(where: { $0.id == "arquiel-takram-moss" }) {
            try? runtime.apply(mossPreset)
            try await capture("ios-argon-01-main-chat-takram-moss-sim") {
                NavigationStack {
                    ChatView(settingsStore: settings, sharedSettings: sharedSettings, viewModel: viewModel, activityStore: activityStore)
                }
            }
            try? runtime.apply(savedTheme)
        }

        // Screen 02: Tasks Panel (Collapsed composer + Goal/Status grouped tasks + Collapsed history)
        await viewModel.startNewConversation()
        let tasksConvId = try XCTUnwrap(conversations.currentConversation?.id)
        _ = await conversations.save(messages: [failSSHMsg, doneRouteMsg, timeoutRouteMsg] + argonChatMessages, to: tasksConvId)
        await conversations.renameConversation(id: tasksConvId, title: "京都旅行")
        viewModel.reloadFromStore(reason: .conversationSwitch)
        var tasksTabState = ChatComposerLocalState()
        tasksTabState.activeDuetTab = .tasks
        try await capture("ios-argon-02-tasks-sheet-sim", dimStatusBar: true) {
            NavigationStack {
                ChatView(
                    settingsStore: settings,
                    sharedSettings: sharedSettings,
                    viewModel: viewModel,
                    activityStore: activityStore,
                    initialComposerState: tasksTabState
                )
            }
        }

        // Screen 03: Hubs Panel (Collapsed composer + Iconless typography + Smart Collections bar)
        var hubsTabState = ChatComposerLocalState()
        hubsTabState.activeDuetTab = .hubs
        try await capture("ios-argon-03-hubs-sheet-sim", dimStatusBar: true) {
            NavigationStack {
                ChatView(
                    settingsStore: settings,
                    sharedSettings: sharedSettings,
                    viewModel: viewModel,
                    activityStore: activityStore,
                    initialComposerState: hubsTabState
                )
            }
        }

        // Screen 04: Background Handoff (In-place morphed "交办 ↗" + "● 云端 · 京都旅行 ⌄")
        await conversations.selectConversation(id: argonId)
        viewModel.reloadFromStore(reason: .conversationSwitch)
        viewModel.inputText = "盯一下 11.16 岚山小火车余票"
        var handoffState = ChatComposerLocalState()
        handoffState.enterBackgroundHandoffMode()
        try await capture("ios-argon-04-background-handoff-sim") {
            NavigationStack {
                ChatView(
                    settingsStore: settings,
                    sharedSettings: sharedSettings,
                    viewModel: viewModel,
                    activityStore: activityStore,
                    initialComposerState: handoffState
                )
            }
        }
    }

    @MainActor
    func testArquielThemePresetsAndPersonalAgentPersonaMedallion() throws {
        let presets = AmberArquielThemePresets.all
        XCTAssertEqual(presets.count, 7)
        let runtime = AmberThemeRuntime.shared
        let snapshot = AmberThemePackTransfer.document(from: runtime)
        defer {
            try? runtime.apply(snapshot)
        }

        for preset in presets {
            XCTAssertNoThrow(try AmberThemePackTransfer.validate(preset), "Preset \(preset.id) must pass validation")
            XCTAssertNoThrow(try runtime.apply(preset), "Preset \(preset.id) must apply cleanly")
            XCTAssertTrue(preset.matches(runtime: runtime), "Preset \(preset.id) must match runtime after apply")
        }

        for mood in [AmberAgentPersonaMood.idle, .running, .needsInput, .blocked, .working, .alert] {
            let medallion = AmberAgentPersonaMedallionView(mood: mood, diameter: 54)
            XCTAssertEqual(medallion.mood, mood)
        }
        // Aliases must stay wired to the four core states for existing call sites.
        XCTAssertEqual(AmberAgentPersonaMood.working, .running)
        XCTAssertEqual(AmberAgentPersonaMood.alert, .blocked)
    }

    @MainActor
    func testAmberPersonaStoreAndMuseReferenceImageBinding() throws {
        let suite = "AmberPersonaStoreTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: tempDir)
        }

        let store = AmberPersonaStore(defaults: defaults, storageDirectory: tempDir)
        XCTAssertEqual(store.selectedPreset, .amberFox)
        XCTAssertTrue(store.autoBindReferenceInImageGen)
        XCTAssertNil(store.primaryReferenceDataURL())

        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 64, height: 64))
        let sampleImage = renderer.image { ctx in
            UIColor(red: 0.78, green: 0.36, blue: 0.14, alpha: 1.0).setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
        }
        let sampleData = try XCTUnwrap(sampleImage.pngData())
        store.addReferenceImage(from: sampleData, label: "三视图设定")
        XCTAssertEqual(store.references.count, 1)

        let refDataURL = try XCTUnwrap(store.primaryReferenceDataURL())
        XCTAssertTrue(refDataURL.hasPrefix("data:image/jpeg;base64,"))

        let enriched = try ChatImageGenerationReference.enrichToolInput(
            #"{"prompt":"琥珀灵狐在京都鸭川散步"}"#,
            messages: [],
            personaReferenceURL: refDataURL
        ).get()
        XCTAssertTrue(enriched.contains("source_image_url"), "Expected generate_image input to bind persona reference URL")
    }

    @MainActor
    func testComposerInputHitTestFocusAndTypingRegression() async throws {
        let suite = "AmberComposerHitTest.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }

        let conversations = IOSConversationStore(baseDirectory: directory, subagentConversationIDsProvider: { [] })
        await conversations.bootstrap()

        let settings = SettingsStore(userDefaults: defaults)
        settings.apiKey = "sk-test"
        let sharedSettings = IOSSharedSettingsStore(userDefaults: defaults)
        let viewModel = ChatViewModel(settingsStore: settings, sharedSettings: sharedSettings)
        viewModel.conversationStore = conversations
        await viewModel.startNewConversation()
        viewModel.inputText = ""

        let dao = IosDatabaseFactory.shared.createDatabase(
            atFilePath: directory.appendingPathComponent("runs.db").path
        ).agentRuntimeDao()
        let center = ConversationActivityCenter(conversationStore: conversations, dao: dao, startedAt: .distantPast)
        let tasks = IOSAdvancedTaskStore(userDefaults: defaults)
        let activityStore = IOSSubAgentActivityStore(
            tasks: tasks,
            defaults: defaults,
            launchedAt: Date(),
            loadRuns: { [] }
        )
        let router = RouterPath()

        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousKey = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previousKey?.makeKey()
        }

        let root = NavigationStack {
            ChatView(
                settingsStore: settings,
                sharedSettings: sharedSettings,
                viewModel: viewModel,
                activityStore: activityStore
            )
        }
        .environment(center)
        .environment(conversations)
        .environment(router)

        let host = UIHostingController(rootView: root)
        window.rootViewController = host
        window.makeKeyAndVisible()
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(300))
        window.layoutIfNeeded()

        func findTextView(in view: UIView) -> UITextView? {
            if let tv = view as? UITextView { return tv }
            for sub in view.subviews {
                if let found = findTextView(in: sub) { return found }
            }
            return nil
        }

        let textView = try XCTUnwrap(findTextView(in: host.view), "Composer UITextView must be mounted")
        XCTAssertTrue(textView.isEditable, "Composer UITextView must be editable in empty conversation")

        let centerInWindow = textView.convert(CGPoint(x: textView.bounds.midX, y: textView.bounds.midY), to: window)
        let hitView = window.hitTest(centerInWindow, with: nil)
        XCTAssertTrue(
            hitView === textView || (hitView?.isDescendant(of: textView) == true),
            "Tapping composer center (\(centerInWindow)) must hit UITextView, but hit: \(String(describing: hitView))"
        )

        _ = textView.becomeFirstResponder()
        textView.insertText("测试主对话输入\n第二行")
        XCTAssertEqual(viewModel.inputText, "测试主对话输入\n第二行")

        // Verify existing conversation with messages also keeps UITextView hit-testable and editable
        if let convId = conversations.currentConversation?.id {
            _ = await conversations.save(
                messages: [UIMessage.companion.user(prompt: "已有历史消息")],
                to: convId
            )
            viewModel.reloadFromStore(reason: .conversationSwitch)
            try await Task.sleep(for: .milliseconds(200))
            window.layoutIfNeeded()
        }

        let centerAfterMessages = textView.convert(CGPoint(x: textView.bounds.midX, y: textView.bounds.midY), to: window)
        let hitAfterMessages = window.hitTest(centerAfterMessages, with: nil)
        XCTAssertTrue(
            hitAfterMessages === textView || (hitAfterMessages?.isDescendant(of: textView) == true),
            "Tapping composer center in existing conversation must hit UITextView, but hit: \(String(describing: hitAfterMessages))"
        )
        textView.insertText("，继续追加")
        XCTAssertEqual(viewModel.inputText, "测试主对话输入\n第二行，继续追加")
    }

    func testDuetBottomSwitcherScrubGestureResolvesAndInterpolatesAcrossTabs() {
        let frames: [AmberDuetModeTab: CGRect] = [
            .chat: CGRect(x: 4, y: 4, width: 88, height: 42),
            .tasks: CGRect(x: 96, y: 4, width: 88, height: 42),
            .hubs: CGRect(x: 188, y: 4, width: 88, height: 42),
        ]

        XCTAssertEqual(AmberDuetBottomSwitcher.resolvedTab(atX: 20, in: frames), .chat)
        XCTAssertEqual(AmberDuetBottomSwitcher.resolvedTab(atX: 135, in: frames), .tasks)
        XCTAssertEqual(AmberDuetBottomSwitcher.resolvedTab(atX: 240, in: frames), .hubs)

        // Halfway between chat (midX=48) and tasks (midX=140) -> x=94 should interpolate midX around 94
        let midwayRect = AmberDuetBottomSwitcher.interpolatedLensRect(
            atX: 94,
            in: frames,
            fallbackTab: .chat
        )
        XCTAssertNotNil(midwayRect)
        if let midwayRect {
            XCTAssertEqual(midwayRect.midX, 94, accuracy: 1.0)
            XCTAssertEqual(midwayRect.width, 88, accuracy: 0.5)
        }

        // Verify "导航与历史" drawer top-right button is "设置" and routes to .settings on the same navigation stack
        XCTAssertEqual(AmberDuetWorkspaceDrawerSheet.topBarTrailingSettingsTitle, "设置")
        XCTAssertEqual(AmberDuetWorkspaceDrawerSheet.topBarTrailingSettingsSystemImage, "gearshape")
        XCTAssertEqual(AmberDuetWorkspaceDrawerSheet.topBarTrailingSettingsAccessibilityId, "chat.duet.topBarSettings")
        XCTAssertEqual(AmberDuetWorkspaceDrawerSheet.topBarTrailingSettingsRoute, .settings)

        let router = RouterPath()
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("DrawerSettingsRoute.\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let conversations = IOSConversationStore(baseDirectory: tempDir, subagentConversationIDsProvider: { [] })
        let drawer = AmberDuetWorkspaceDrawerSheet(
            conversationStore: conversations,
            gateway: MacGatewayStore.shared,
            onSelectConversation: { _ in },
            onNewConversation: {},
            onOpenAllHistory: { router.navigate(to: .home) },
            onNavigate: { destination in router.navigate(to: destination) }
        )
        drawer.handleTopBarSettingsTap(performNavigateImmediately: true)
        XCTAssertEqual(router.path, [.settings], "Tapping top-right 设置 in 导航与历史 must push .settings onto RouterPath")
        XCTAssertEqual(
            AmberDuetWorkspaceDrawerSheet.preferredPresentationDetents,
            [.large],
            "导航与历史 drawer must use [.large] so downward swipe dismisses in one stroke without catching at .medium"
        )
    }

    @MainActor
    func testFloatingSheetSwipeDownSmoothnessPolicyAndScrollBridge() {
        let initialSize = CGSize(width: 402, height: 874)
        let recessedCardSize = CGSize(width: 402, height: 812)

        // 1. Initial layout accepted when no modal sheet is presented
        XCTAssertTrue(ChatSheetDismissSmoothnessPolicy.shouldAcceptChatGeometryUpdate(
            currentSize: .zero, proposedSize: initialSize, safeAreaTop: 62, isModalSheetPresented: false))

        // 2. While any modal sheet is presented or being swiped down, underlying ChatView geometry updates are rejected.
        XCTAssertFalse(ChatSheetDismissSmoothnessPolicy.shouldAcceptChatGeometryUpdate(
            currentSize: initialSize, proposedSize: recessedCardSize, safeAreaTop: 0, isModalSheetPresented: true))
        XCTAssertFalse(ChatSheetDismissSmoothnessPolicy.shouldAcceptChatGeometryUpdate(
            currentSize: initialSize, proposedSize: recessedCardSize, safeAreaTop: 62, isModalSheetPresented: true))

        // 3. Even if a transient card-recess pass arrives with safeAreaTop == 0 on portrait, ignore it.
        XCTAssertFalse(ChatSheetDismissSmoothnessPolicy.shouldAcceptChatGeometryUpdate(
            currentSize: initialSize, proposedSize: recessedCardSize, safeAreaTop: 0, isModalSheetPresented: false))
        XCTAssertFalse(ChatSheetDismissSmoothnessPolicy.shouldAcceptApprovalContainerHeightUpdate(
            currentHeight: 778, proposedHeight: 840, safeAreaTop: 0, isModalSheetPresented: false))
        XCTAssertFalse(ChatSheetDismissSmoothnessPolicy.shouldAcceptApprovalContainerHeightUpdate(
            currentHeight: 778, proposedHeight: 840, safeAreaTop: 62, isModalSheetPresented: true))

        // 4. Global tap-region frame observers short-circuit to .null without evaluating closure when closed or covered.
        var evaluatedCount = 0
        let sampleFrame = CGRect(x: 20, y: 60, width: 200, height: 44)
        let suppressedWhenPanelClosed = ChatSheetDismissSmoothnessPolicy.effectiveGlobalTapFrame(
            { evaluatedCount += 1; return sampleFrame }(), isPanelOpen: false, isModalSheetPresented: false)
        XCTAssertTrue(suppressedWhenPanelClosed.isNull)
        XCTAssertEqual(evaluatedCount, 0)

        let suppressedWhenSheetPresented = ChatSheetDismissSmoothnessPolicy.effectiveGlobalTapFrame(
            { evaluatedCount += 1; return sampleFrame }(), isPanelOpen: true, isModalSheetPresented: true)
        XCTAssertTrue(suppressedWhenSheetPresented.isNull)
        XCTAssertEqual(evaluatedCount, 0)

        let activeWhenPanelOpenAndNoSheet = ChatSheetDismissSmoothnessPolicy.effectiveGlobalTapFrame(
            { evaluatedCount += 1; return sampleFrame }(), isPanelOpen: true, isModalSheetPresented: false)
        XCTAssertEqual(activeWhenPanelOpenAndNoSheet, sampleFrame)
        XCTAssertEqual(evaluatedCount, 1)

        // 5. Inline Duet floating panels (任务 / 中心) support downward swipe-to-dismiss, mid-drag reversal,
        // and cancelled/failed pan gestures must spring back without dismissing.
        XCTAssertEqual(ChatSheetDismissSmoothnessPolicy.inlinePanelDragCoordinateSpace, .global)
        var simulatedOffsetY: CGFloat = 0
        for globalDeltaY in [CGFloat(24), 68, 124, 180] {
            simulatedOffsetY = ChatSheetDismissSmoothnessPolicy.updatedInlineDuetPanelDragOffsetY(
                currentOffsetY: simulatedOffsetY, translation: CGSize(width: 4, height: globalDeltaY))
            XCTAssertEqual(simulatedOffsetY, globalDeltaY)
        }
        simulatedOffsetY = ChatSheetDismissSmoothnessPolicy.updatedInlineDuetPanelDragOffsetY(
            currentOffsetY: simulatedOffsetY, translation: CGSize(width: 12, height: 4))
        XCTAssertEqual(simulatedOffsetY, 4, "Active panel drag must track upward reversal even when |dy| < |dx| near origin")
        XCTAssertTrue(ChatSheetDismissSmoothnessPolicy.shouldDismissInlineDuetPanel(translationY: 72, predictedEndTranslationY: 80))
        XCTAssertTrue(ChatSheetDismissSmoothnessPolicy.shouldDismissInlineDuetPanel(translationY: 32, predictedEndTranslationY: 140))
        XCTAssertFalse(ChatSheetDismissSmoothnessPolicy.shouldDismissInlineDuetPanel(translationY: 18, predictedEndTranslationY: 12),
            "Mid-drag upward reversal must spring back instead of dismissing")

        final class SyntheticInlinePanelPanGesture: UIPanGestureRecognizer {
            var syntheticState: UIGestureRecognizer.State = .possible
            var syntheticTranslation: CGPoint = .zero
            var syntheticVelocity: CGPoint = .zero
            override var state: UIGestureRecognizer.State {
                get { syntheticState }
                set { syntheticState = newValue }
            }
            override func translation(in view: UIView?) -> CGPoint { syntheticTranslation }
            override func velocity(in view: UIView?) -> CGPoint { syntheticVelocity }
        }
        let callbacks = AmberInlinePanelDragCallbacks()
        let sameIdentityRef = callbacks
        var bridgeOffsetY: CGFloat = 0
        var dismissCount = 0
        var cancelCount = 0
        callbacks.onChanged = { delta in
            bridgeOffsetY = ChatSheetDismissSmoothnessPolicy.updatedInlineDuetPanelDragOffsetY(
                currentOffsetY: bridgeOffsetY, translation: delta)
        }
        callbacks.onEnded = { y, predY in
            if ChatSheetDismissSmoothnessPolicy.shouldDismissInlineDuetPanel(translationY: y, predictedEndTranslationY: predY) {
                dismissCount += 1
            }
            bridgeOffsetY = 0
        }
        callbacks.onCancelled = {
            cancelCount += 1
            bridgeOffsetY = 0
        }
        XCTAssertEqual(callbacks, sameIdentityRef, "Callback owner must preserve reference equality across closure updates")
        let bridgeScrollView = UIScrollView(frame: CGRect(x: 0, y: 0, width: 390, height: 500))
        let bridgeCoordinator = AmberInlinePanelScrollDismissBridge.Coordinator(callbacks: callbacks)
        bridgeCoordinator.attach(to: bridgeScrollView)
        let pan = SyntheticInlinePanelPanGesture()
        func sendPan(_ state: UIGestureRecognizer.State, y: CGFloat, vy: CGFloat = 0) {
            pan.syntheticState = state
            pan.syntheticTranslation = CGPoint(x: 0, y: y)
            pan.syntheticVelocity = CGPoint(x: 0, y: vy)
            bridgeCoordinator.handlePan(pan)
        }
        // 5a. Cancelled / failed after crossing threshold must reset offset and NEVER dismiss.
        sendPan(.began, y: 0)
        bridgeScrollView.contentOffset.y = -18 // UIKit's rubber band before the bridge takes over.
        sendPan(.changed, y: 110)
        XCTAssertEqual(bridgeOffsetY, 110)
        XCTAssertEqual(bridgeScrollView.contentOffset.y, 0, "The panel drag must remove the list's separate rubber band")
        bridgeScrollView.contentOffset.y = -26
        XCTAssertEqual(bridgeScrollView.contentOffset.y, 0, "UIKit updates arriving after the pan callback must stay pinned")
        sendPan(.cancelled, y: 110, vy: 400)
        XCTAssertEqual(bridgeOffsetY, 0)
        bridgeScrollView.contentOffset.y = 24
        XCTAssertEqual(bridgeScrollView.contentOffset.y, 24, "Cancellation must restore ordinary list scrolling")
        bridgeScrollView.contentOffset = .zero
        XCTAssertEqual(dismissCount, 0, "Cancelled pan past threshold must not dismiss inline panel")
        XCTAssertEqual(cancelCount, 1)
        sendPan(.began, y: 0)
        sendPan(.changed, y: 96)
        sendPan(.failed, y: 96, vy: 300)
        XCTAssertEqual(bridgeOffsetY, 0)
        XCTAssertEqual(dismissCount, 0, "Failed pan past threshold must not dismiss inline panel")
        XCTAssertEqual(cancelCount, 2)
        // 5b. Mid-drag reversal then .ended springs back without dismissing; normal .ended past threshold dismisses.
        sendPan(.began, y: 0)
        sendPan(.changed, y: 88)
        bridgeScrollView.contentOffset.y = 9
        sendPan(.changed, y: 14)
        XCTAssertEqual(bridgeScrollView.contentOffset.y, 0, "Reversing an active panel drag must keep the list at its top")
        sendPan(.ended, y: 14, vy: -80)
        XCTAssertEqual(dismissCount, 0)
        sendPan(.began, y: 0)
        sendPan(.changed, y: 92)
        sendPan(.ended, y: 92, vy: 120)
        XCTAssertEqual(dismissCount, 1)
        // 5c. Content scroll handoff: starting scrolled down or scrolling into content first does not drag panel.
        bridgeScrollView.contentOffset = CGPoint(x: 0, y: 48)
        sendPan(.began, y: 0)
        sendPan(.changed, y: 80)
        XCTAssertEqual(bridgeOffsetY, 0)
        XCTAssertEqual(bridgeScrollView.contentOffset.y, 48)
        bridgeScrollView.contentOffset = .zero
        sendPan(.began, y: 0)
        sendPan(.changed, y: -32)
        sendPan(.changed, y: 80)
        XCTAssertEqual(bridgeOffsetY, 0, "Scrolling into content first must not hijack reversal into panel drag")

        // 6. AmberSheetScrollDismissBridge binds contentScrollView(for: .top) on both direct UIViewController
        // and UINavigationController so UISheetPresentationController coordinates pull-to-dismiss from frame 0.
        let scrollView = UIScrollView()
        let childVC = UIViewController()
        let navVC = UINavigationController(rootViewController: childVC)
        AmberSheetScrollDismissBridge.bindTopContentScrollView(scrollView, to: childVC)
        XCTAssertIdentical(childVC.contentScrollView(for: .top), scrollView)
        XCTAssertIdentical(navVC.contentScrollView(for: .top), scrollView)
    }

    @MainActor
    func testNeedsDecisionClassificationAndStructuredDeliverableExtraction() throws {
        let suite = "AmberTaskDecisionDeliverableTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }

        // 1. Verify extractDeliverableSummary strips internal headers, extracts 1-3 bullets, and captures decisionPrompt.
        let markdownWithDecision = """
        # Settlement Report
        ## 核心结论
        京都大德寺下午步行路线已筛查完毕，推荐主走高桐院与龙源院。

        - **14:00 龙源院 & 高桐院**：枯山水与枫竹参道最清静，避开旅行团高峰
        - **15:30 今宫神社东门**：顺路品尝百年烤麻薯
        - **伴手礼动线**：返程经寺町通一保堂本店采购罐装玉露
        - **备选支线**：紫野和果子老铺

        [待拍板] 晚间餐食要预订怀石料理（需押金）还是先留白去鸭川居酒屋？
        """
        let extracted = AmberUnifiedTaskBuilder.extractDeliverableSummary(from: markdownWithDecision)
        XCTAssertTrue(extracted.needsDecision)
        let confirmed = markdownWithDecision.replacingOccurrences(of: "[待拍板]", with: "[已确认]")
        XCTAssertFalse(AmberUnifiedTaskBuilder.extractDeliverableSummary(from: confirmed).needsDecision)
        XCTAssertEqual(AmberUnifiedTaskBuilder.extractDeliverableSummary(from: markdownWithDecision), extracted)
        XCTAssertEqual(extracted.headline, "京都大德寺下午步行路线已筛查完毕，推荐主走高桐院与龙源院。")
        XCTAssertEqual(extracted.bullets.count, 3, "Deliverable bullets must be capped at 1-3 key points")
        XCTAssertEqual(extracted.bullets.first, "14:00 龙源院 & 高桐院：枯山水与枫竹参道最清静，避开旅行团高峰")
        XCTAssertEqual(extracted.decisionPrompt, "晚间餐食要预订怀石料理（需押金）还是先留白去鸭川居酒屋？")
        XCTAssertEqual(
            AmberUnifiedTaskBuilder.resultPreview(from: markdownWithDecision),
            "京都大德寺下午步行路线已筛查完毕，推荐主走高桐院与龙源院。"
        )

        // 2. Verify buildTasks distinguishes 等我拍板 / 待你确认 / 执行失败 in needsAttention,
        // and surfaces usable deliverable conclusions for completed tasks in recent.
        let hubStore = AmberHubStore(defaults: defaults)
        let tasksStore = IOSAdvancedTaskStore(userDefaults: defaults)
        let subAgentStore = IOSSubAgentActivityStore(
            tasks: tasksStore,
            defaults: defaults,
            launchedAt: Date(),
            loadRuns: { [] }
        )
        let wakeStore = IOSWakeTaskStore(fileURL: directory.appendingPathComponent("wake-decision.json"))

        // 2a. SubAgent that finished phase 1 and awaits user decision ([待拍板]) -> needsAttention ("等我拍板")
        let decisionSubAgentRecord = tasksStore.startTask(
            id: "thread:conv-kyoto-route",
            kind: .subAgent,
            title: "筛选京都大德寺步行与晚餐方案",
            objective: "完成步行路线初筛并确认晚餐预订"
        )
        _ = tasksStore.updateTask(
            id: decisionSubAgentRecord.id,
            status: .completed,
            resultSummary: markdownWithDecision,
            now: Date().addingTimeInterval(30)
        )
        let updatedDecisionRecord = try XCTUnwrap(tasksStore.task(id: decisionSubAgentRecord.id))

        // 2b. SubAgent waiting for tool approval -> needsAttention ("待你确认")
        let approvalSubAgentRecord = tasksStore.startTask(
            id: "thread:conv-ssh-approval",
            kind: .subAgent,
            title: "生产机防火墙规则变更",
            objective: "等待授权执行 ufw allow"
        )
        _ = tasksStore.updateTask(
            id: approvalSubAgentRecord.id,
            status: .approvalRequired,
            now: Date().addingTimeInterval(20)
        )
        let updatedApprovalRecord = try XCTUnwrap(tasksStore.task(id: approvalSubAgentRecord.id))

        // 2c. Advanced remote command that failed and is retryable -> needsAttention ("执行失败")
        let failedExecRecord = tasksStore.startTask(
            id: "exec-ssh-jump", kind: .remoteCommand, title: "同步跳板机日志归档", objective: "拉取最近 24h nginx 日志")
        _ = tasksStore.updateTask(
            id: failedExecRecord.id, status: .failed, error: "SSH 私钥格式校验未通过", retryable: true, now: Date().addingTimeInterval(10))

        // 2c-ii. Historical Model Council ("自由群聊 · ...") failures/interruptions must settle into recent instead of polluting needsAttention.
        let failedCouncilRecord = tasksStore.startTask(
            id: "council-freechat-empty-topic", kind: .modelCouncil,
            title: "自由群聊 · Synthetic council topic alpha", objective: "Synthetic council objective alpha")
        _ = tasksStore.updateTask(
            id: failedCouncilRecord.id, status: .failed, resultSummary: "最终议题没有返回内容。",
            error: "最终议题没有返回内容。", retryable: true, now: Date().addingTimeInterval(9))
        let interruptedCouncilRecord = tasksStore.startTask(
            id: "council-freechat-interrupted", kind: .modelCouncil,
            title: "自由群聊 · Synthetic council topic beta", objective: "Synthetic council objective beta")
        _ = tasksStore.updateTask(
            id: interruptedCouncilRecord.id, status: .interrupted, resultSummary: "模型议会因应用进程结束而中断。",
            retryable: false, metadata: ["interruption_reason": "process_terminated"], now: Date().addingTimeInterval(8))

        // 2d. Completed SubAgent with clean Markdown deliverable -> recent ("已完成" + usable conclusion & bullets)
        let completedDeliverableMarkdown = """
        # Settlement Report
        ## 交付结论
        已生成机房闪烁异常轻量检测方案，帧间差分过滤可省去 85% 无效算力。
        1. 预处理：采用 L1 帧间差分阈值 0.04 剔除静止监控片段
        2. 模型结构：MobileNetV3-Small + 3D 时序卷积头，参数量 1.8M
        3. 部署方式：导出 CoreML INT8 权重，单帧推理耗时 4.2ms
        """
        let completedSubAgentRecord = tasksStore.startTask(
            id: "thread:conv-video-model", kind: .subAgent, title: "整理机房闪烁检测模型方案", objective: "输出轻量训练与部署参数")
        _ = tasksStore.updateTask(
            id: completedSubAgentRecord.id, status: .completed, resultSummary: completedDeliverableMarkdown, now: Date().addingTimeInterval(5))
        let updatedCompletedRecord = try XCTUnwrap(tasksStore.task(id: completedSubAgentRecord.id))

        subAgentStore.reconcile([
            try XCTUnwrap(IOSSubAgentActivityStore.activity(updatedDecisionRecord)),
            try XCTUnwrap(IOSSubAgentActivityStore.activity(updatedApprovalRecord)),
            try XCTUnwrap(IOSSubAgentActivityStore.activity(updatedCompletedRecord))
        ])

        let groups = AmberUnifiedTaskBuilder.buildTasks(
            gateway: MacGatewayStore.shared, subAgentStore: subAgentStore, taskStore: tasksStore, wakeStore: wakeStore, hubStore: hubStore)

        // Repeated bottom-badge reads must not rescan the same completed output.
        let previouslyEnabled = ChatRenderProbe.enabled
        ChatRenderProbe.enabled = true
        ChatRenderProbe.reset()
        let cpuStart = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        let wallStart = ProcessInfo.processInfo.systemUptime
        for _ in 0..<20 {
            let repeated = AmberUnifiedTaskBuilder.buildTasks(gateway: MacGatewayStore.shared,
                subAgentStore: subAgentStore, taskStore: tasksStore, wakeStore: wakeStore, hubStore: hubStore)
            XCTAssertEqual(repeated, groups)
        }
        let cpuMs = Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - cpuStart) / 1e6
        let wallMs = (ProcessInfo.processInfo.systemUptime - wallStart) * 1_000
        let parses = ChatRenderProbe.counts["task-summary-parse"]?.values.reduce(0, +) ?? 0
        ChatRenderProbe.enabled = previouslyEnabled
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("build/StreamingPerfEvidence/promotion-120")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: ["repeatedReads": 20, "mainCPUMs": cpuMs,
            "wallMs": wallMs, "summaryParses": parses, "sameGroups": true], options: .prettyPrinted)
            .write(to: folder.appendingPathComponent("task-badge-repeated-reads.json"))
        XCTAssertEqual(parses, 0, "不变任务结果的徽标刷新不应反复扫描Markdown正文")

        let decisionItem = try XCTUnwrap(groups.needsAttention.first { $0.title == "筛选京都大德寺步行与晚餐方案" })
        XCTAssertEqual(decisionItem.statusText, "等我拍板")
        XCTAssertTrue(decisionItem.isNeedsDecision)
        XCTAssertEqual(decisionItem.decisionPrompt, "晚间餐食要预订怀石料理（需押金）还是先留白去鸭川居酒屋？")
        XCTAssertEqual(decisionItem.deliverableBullets.count, 3)
        XCTAssertEqual(decisionItem.quickActions.map(\.title), ["拍板继续", "调整方向"])
        let continuedItem = decisionItem.applyingQuickDecision(decisionItem.quickActions[0])
        XCTAssertEqual(continuedItem.actionTitle, "拍板继续，按当前前序结论推进下一步")

        let approvalItem = try XCTUnwrap(groups.needsAttention.first { $0.title == "生产机防火墙规则变更" })
        XCTAssertEqual(approvalItem.statusText, "待你确认")
        XCTAssertEqual(approvalItem.quickActions.first?.title, "去确认")

        let failedItem = try XCTUnwrap(groups.needsAttention.first { $0.title == "同步跳板机日志归档" })
        XCTAssertEqual(failedItem.statusText, "执行失败")
        XCTAssertEqual(failedItem.quickActions.first?.title, "重试")

        XCTAssertFalse(
            groups.needsAttention.contains { $0.title.hasPrefix("自由群聊 · ") },
            "Model council terminal failures/interruptions must not stick in 等你处理 or trigger the red attention badge"
        )
        let recentFailedCouncil = try XCTUnwrap(groups.recent.first { $0.id == "exec:council-freechat-empty-topic" })
        XCTAssertEqual(recentFailedCouncil.phase, .timedOutOrFailedTerminal)
        XCTAssertEqual(recentFailedCouncil.statusText, "执行失败")
        XCTAssertNil(recentFailedCouncil.actionTitle)
        XCTAssertFalse(recentFailedCouncil.hasDeliverablePreview)
        let recentInterruptedCouncil = try XCTUnwrap(groups.recent.first { $0.id == "exec:council-freechat-interrupted" })
        XCTAssertEqual(recentInterruptedCouncil.phase, .timedOutOrFailedTerminal)
        XCTAssertNil(recentInterruptedCouncil.actionTitle)

        let completedItem = try XCTUnwrap(groups.recent.first { $0.title == "整理机房闪烁检测模型方案" })
        XCTAssertEqual(completedItem.statusText, "已完成")
        XCTAssertEqual(completedItem.resultText, "已生成机房闪烁异常轻量检测方案，帧间差分过滤可省去 85% 无效算力。")
        XCTAssertEqual(completedItem.subtitle, "已生成机房闪烁异常轻量检测方案，帧间差分过滤可省去 85% 无效算力。")
        XCTAssertNotEqual(completedItem.subtitle, "本机后台 · 已完成")
        XCTAssertEqual(completedItem.deliverableBullets.count, 3)
        XCTAssertTrue(completedItem.hasDeliverablePreview)
        XCTAssertEqual(AmberDuetTaskCenterCard.initialRecentPreviewCount, 3)

        // 3. Verify inline AmberDuetTaskCenterCard (isEmbeddedInModalSheet == false) mounts an active vertical UIScrollView
        // and respects bounded container height without overflowing.
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousKey = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 540)
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previousKey?.makeKey()
        }

        let inlineCard = AmberDuetTaskCenterCard(
            gateway: MacGatewayStore.shared,
            subAgentStore: subAgentStore,
            taskStore: tasksStore,
            wakeStore: wakeStore,
            hubStore: hubStore,
            isEmbeddedInModalSheet: false,
            onOpenFullTaskBoard: {}
        )
        .frame(width: 390, height: 540)
        let cardHost = UIHostingController(rootView: inlineCard)
        window.rootViewController = cardHost
        window.makeKeyAndVisible()
        window.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))
        window.layoutIfNeeded()

        func findScrollViews(in view: UIView) -> [UIScrollView] {
            var result: [UIScrollView] = []
            if let sv = view as? UIScrollView {
                result.append(sv)
            }
            for sub in view.subviews {
                result.append(contentsOf: findScrollViews(in: sub))
            }
            return result
        }
        let mountedScrollViews = findScrollViews(in: cardHost.view)
        XCTAssertFalse(mountedScrollViews.isEmpty, "Inline AmberDuetTaskCenterCard must mount a vertical UIScrollView so tasks can scroll")
        if let primaryScrollView = mountedScrollViews.first {
            XCTAssertTrue(primaryScrollView.isScrollEnabled)
            XCTAssertLessThanOrEqual(primaryScrollView.frame.height, 540)
        }
    }

    func testWakeTaskNavigationSwitchesMainConversationInsteadOfSubAgentRoute() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let composerSource = try String(
            contentsOf: root.appendingPathComponent("iosApp/iosApp/Chat/Composer/ChatViewComposer.swift"),
            encoding: .utf8
        )
        let start = try XCTUnwrap(composerSource.range(of: "func openUnifiedTask(_ task: AmberUnifiedTaskItem)"))
        let tail = composerSource[start.lowerBound...]
        let end = tail.range(of: "var isCloudMainDialogueActive") ?? tail.endIndex..<tail.endIndex
        let openUnifiedTaskBody = String(tail[..<end.lowerBound])

        if let wakeRange = openUnifiedTaskBody.range(of: "case .wakeConversation") {
            let afterWake = openUnifiedTaskBody[wakeRange.lowerBound...]
            let nextCase = afterWake.dropFirst().range(of: "case .")
            let wakeBranch = nextCase.map { String(afterWake[..<$0.lowerBound]) } ?? String(afterWake)
            XCTAssertFalse(
                wakeBranch.contains("router.navigate(to: .subAgentConversation"),
                "本地唤醒任务属于主会话（或由 openSubAgentSourceConversation 自动判别），不得直接路由至 SubAgentConversationView 导致追问报 unknown_target"
            )
            XCTAssertTrue(
                wakeBranch.contains("openSubAgentSourceConversation"),
                "唤醒任务跳转应复用 openSubAgentSourceConversation 切换回真实所属会话"
            )
        } else {
            XCTFail("Expected case .wakeConversation in openUnifiedTask")
        }
    }

    func testQuickDecisionsRouteApprovalsAndCloudInputsToTrueOwnersWithoutFakingApproval() async throws {
        let suite = "AmberQuickDecisionRouting.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        actor CloudInputCapture {
            var workItemInputs: [(path: String, body: String)] = []
            func record(path: String, body: String) {
                workItemInputs.append((path, body))
            }
        }
        let capture = CloudInputCapture()
        let client = MacGatewayClient(
            addrs: ["cloud.example"],
            port: 443,
            fingerprint: "fp",
            token: "tok",
            transport: { req, _ in
                let url = req.url!
                let resp = HTTPURLResponse(url: url, statusCode: 202, httpVersion: "HTTP/1.1", headerFields: nil)!
                if req.httpMethod == "POST" && url.path.hasPrefix("/v2/work-items/") && url.path.hasSuffix("/inputs") {
                    let body = req.httpBody.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                    await capture.record(path: url.path, body: body)
                    let receiptJSON = #"""
                    {
                      "eventId": "ev-in-1",
                      "requestId": "req-in-1",
                      "topicId": "topic-1",
                      "workItemIds": ["work-wait-1"],
                      "state": "received",
                      "replayed": false
                    }
                    """#
                    return (Data(receiptJSON.utf8), resp)
                }
                if req.httpMethod == "GET" && url.path == "/v2/work-items/work-wait-1" {
                    let detailJSON = #"""
                    {
                      "workItem": {"id": "work-wait-1", "agentId": "main", "title": "云端架构评审", "state": "WORKING", "progress": "继续推进中", "updatedAtMs": 1793500050000},
                      "brief": "评审跨端协议",
                      "sessionArchived": false
                    }
                    """#
                    let ok = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
                    return (Data(detailJSON.utf8), ok)
                }
                let notFound = HTTPURLResponse(url: url, statusCode: 404, httpVersion: "HTTP/1.1", headerFields: nil)!
                return (Data(#"{"error":"not_found"}"#.utf8), notFound)
            }
        )

        let gateway = MacGatewayStore(defaults: defaults)
        gateway.configureForTesting(
            connection: .init(gatewayId: "gw-1", name: "Cloud", addrs: ["cloud.example"], port: 443, fingerprint: "fp", deviceId: "dev-1"),
            client: client
        )
        gateway.cloudTasks = [
            MacGatewayCloudTaskRecord(
                gatewayId: "gw-1",
                deviceId: "dev-1",
                request: MacGatewayCloudTaskRequest(requestId: "req-wait-1", text: "评审跨端协议", title: "云端架构评审"),
                workItemId: "work-wait-1",
                workItem: MacGatewayCloudWorkItem(id: "work-wait-1", agentId: "main", title: "云端架构评审", state: .waiting, progress: "等待拍板", updatedAtMs: 1793500040000),
                detail: nil,
                replayed: false,
                lastError: nil,
                createdAt: Date(),
                updatedAt: Date()
            )
        ]

        let hubStore = AmberHubStore(defaults: defaults)
        let tasksStore = IOSAdvancedTaskStore(userDefaults: defaults)
        let subAgentStore = IOSSubAgentActivityStore(tasks: tasksStore, defaults: defaults, loadRuns: { [] })

        var openedTasks: [AmberUnifiedTaskItem] = []
        var followups: [AmberUnifiedTaskItem] = []
        let panel = AmberDuetTaskCenterCard(
            gateway: gateway,
            subAgentStore: subAgentStore,
            taskStore: tasksStore,
            hubStore: hubStore,
            onOpenFullTaskBoard: {},
            onOpenTask: { openedTasks.append($0) },
            onFollowupTask: { followups.append($0) }
        )

        // 1. 待审批项点「去确认」（confirmApproval）必须打开真实审批所有者（如 .gatewayBoard(.mac)），绝不能塞入本地聊天框伪造审批
        let approvalItem = AmberUnifiedTaskItem(
            id: "board:approval-high-risk-1",
            title: "生产库迁移脚本执行",
            subtitle: "等待工具审批 · Mac",
            statusText: "待你确认",
            actionButtonTitle: "去确认",
            phase: .needsAttention,
            ownership: .backgroundRun,
            quickActions: AmberUnifiedTaskBuilder.approvalQuickActions(),
            destination: .gatewayBoard(.mac),
            source: .gatewayBoardItem("approval-high-risk-1")
        )
        await panel.handleQuickDecision(approvalItem.quickActions[0], for: approvalItem)
        XCTAssertTrue(followups.isEmpty, "confirmApproval 绝不能写入聊天输入框伪造授权")
        XCTAssertEqual(openedTasks.map(\.destination), [.gatewayBoard(.mac)])

        // 2. 云端 WAITING 任务点「拍板继续」（approveAndContinue）应直投真实 POST /v2/work-items/{id}/inputs
        openedTasks.removeAll()
        let cloudWaitingItem = AmberUnifiedTaskItem(
            id: "cloud:req-wait-1",
            title: "云端架构评审",
            subtitle: "前序阶段已就绪 · 云端",
            statusText: "等我拍板",
            actionButtonTitle: "拍板继续",
            phase: .needsAttention,
            ownership: .delegated,
            decisionPrompt: "是否按方案 A 继续？",
            quickActions: AmberUnifiedTaskBuilder.decisionQuickActions(decisionPrompt: "是否按方案 A 继续？"),
            destination: .cloudTaskDetail(requestId: "req-wait-1"),
            source: .cloudTask("req-wait-1")
        )
        await panel.handleQuickDecision(cloudWaitingItem.quickActions[0], for: cloudWaitingItem)
        gateway.stopCloudDialoguePolling()
        gateway.stopCloudTaskPolling()
        let recordedInputs = await capture.workItemInputs
        XCTAssertEqual(recordedInputs.count, 1, "云端待拍板任务的拍板继续应发送到真实 /v2/work-items/work-wait-1/inputs")
        XCTAssertEqual(recordedInputs.first?.path, "/v2/work-items/work-wait-1/inputs")
        XCTAssertTrue(followups.isEmpty)

        // 3. 本地子代理（thread:<childId>）拍板应路由到真实子会话而非塞进当前无关主会话输入框
        let childId = UUID().uuidString.lowercased()
        let subAgentDecisionItem = AmberUnifiedTaskItem(
            id: "subagent:run-child-1",
            title: "检索论文引用",
            subtitle: "前序步骤已就绪 · 本机后台",
            statusText: "等我拍板",
            actionButtonTitle: "拍板继续",
            phase: .needsAttention,
            ownership: .backgroundRun,
            decisionPrompt: "是否扩展到 2026 年预印本？",
            quickActions: AmberUnifiedTaskBuilder.decisionQuickActions(decisionPrompt: "是否扩展到 2026 年预印本？"),
            destination: .subAgentConversation(conversationId: childId),
            source: .localSubAgent("run-child-1")
        )
        await panel.handleQuickDecision(subAgentDecisionItem.quickActions[0], for: subAgentDecisionItem)
        XCTAssertTrue(followups.isEmpty, "子代理拍板应进入其真实所属子会话而非塞入无关主聊天框")
        XCTAssertEqual(openedTasks.map(\.destination), [.subAgentConversation(conversationId: childId)])
    }

    func testUnifiedTaskBuilderIncludesCloudDialogueWorkItemsRedactsSecretsAndResolvesTrueHubOwnership() async throws {
        let suite = "AmberTaskBuilderCloudAndHub.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }

        let schedulesJSON = #"{"schedules":[{"id":"sched-global-1","name":"每日健康巡检","rule":"每天 09:00","enabled":true,"running":false,"autoApprovesHighRisk":false}]}"#
        let client = MacGatewayClient(
            addrs: ["cloud.example"],
            port: 443,
            fingerprint: "fp",
            token: "tok",
            transport: { req, _ in
                let url = req.url!
                let ok = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
                if url.path.hasSuffix("/schedules") {
                    return (Data(schedulesJSON.utf8), ok)
                }
                let notFound = HTTPURLResponse(url: url, statusCode: 404, httpVersion: "HTTP/1.1", headerFields: nil)!
                return (Data(#"{"error":"not_found"}"#.utf8), notFound)
            }
        )
        let gateway = MacGatewayStore(defaults: defaults)
        gateway.configureForTesting(
            connection: .init(gatewayId: "gw-task-5", name: "Cloud", addrs: ["cloud.example"], port: 443, fingerprint: "fp", deviceId: "dev-5"),
            client: client
        )
        await gateway.refreshSchedules()

        // 注入云主对话派生的后台 WorkItem 事件（含敏感凭据 sk-... 与 Bearer token）
        let secretToken = "sk-live-secret-credential-99887766"
        let page = MacGatewayCloudDialogueEventsPage(
            items: [
                MacGatewayCloudDialogueEvent(
                    seq: 1,
                    id: "ev-u-secret",
                    kind: .userMessage,
                    role: "user",
                    text: "帮我巡检线上网关，测试密钥 api_key=\(secretToken)",
                    topicId: "topic-ops",
                    workItemId: "work-dlg-42",
                    outcome: nil,
                    soulRevision: nil
                ),
                MacGatewayCloudDialogueEvent(
                    seq: 2,
                    id: "ev-p-secret",
                    kind: .processEvent,
                    role: "assistant",
                    text: "正在用 Authorization: Bearer \(secretToken) 校验上游连通性",
                    topicId: "topic-ops",
                    workItemId: "work-dlg-42",
                    outcome: nil,
                    soulRevision: nil
                )
            ],
            nextCursor: 2,
            soulRevision: nil
        )
        gateway.ingestCloudDialogueEventsPage(page, requestedAfter: 0)
        gateway.persistCloudDialogueState(immediately: true)

        // 1. 验证 UserDefaults 落盘快照已脱敏，不含明文凭据
        let persistedData = try XCTUnwrap(defaults.data(forKey: MacGatewayStore.cloudDialogueStateKey))
        let persistedRawString = try XCTUnwrap(String(data: persistedData, encoding: .utf8))
        XCTAssertFalse(
            persistedRawString.contains(secretToken),
            "macGateway.cloudDialogue.v1 落盘数据必须脱敏，不得将明文密钥写入 UserDefaults"
        )

        // 2. 配置两个 Hub：京都旅行（绑定 convKyoto）与当前激活的小说中心（.hubIsolated，无绑定任务）
        let hubStore = AmberHubStore(defaults: defaults)
        let convKyoto = UUID().uuidString.lowercased()
        let hubKyoto = hubStore.createHub(
            title: "京都旅行",
            template: .general,
            memoryPolicy: .sharedWithGlobal,
            conversationIds: [convKyoto],
            makeActive: false
        )
        let hubIsolated = hubStore.createHub(
            title: "雾港深度研究",
            template: .research,
            memoryPolicy: .hubIsolated,
            conversationIds: [],
            makeActive: true
        )
        XCTAssertEqual(hubStore.activeHubId, hubIsolated.id)

        let wakeStore = IOSWakeTaskStore(fileURL: directory.appendingPathComponent("wake-hub.json"))
        _ = try wakeStore.schedule(
            conversationID: convKyoto,
            sourceRunID: "run-kyoto",
            origin: IOSWakeOrigin(userMessageID: "m-kyoto", userText: "明早提醒我查岚山余票"),
            title: "查岚山小火车余票",
            prompt: "查询余票",
            fireAt: Date().addingTimeInterval(1_800),
            event: nil,
            requiresForeground: false,
            requestID: "req-kyoto-wake"
        )
        let tasksStore = IOSAdvancedTaskStore(userDefaults: defaults)
        let subAgentStore = IOSSubAgentActivityStore(tasks: tasksStore, defaults: defaults, loadRuns: { [] })

        // 3. 全部中心视图必须能看到云主对话派生的后台 WorkItem（work-dlg-42）
        let allGroups = AmberUnifiedTaskBuilder.buildTasks(
            gateway: gateway,
            subAgentStore: subAgentStore,
            taskStore: tasksStore,
            wakeStore: wakeStore,
            hubStore: hubStore,
            filterHubId: nil
        )
        XCTAssertTrue(
            allGroups.running.contains { $0.id.contains("work-dlg-42") },
            "云主对话派生的后台 WorkItem 必须纳入统一任务面板 running 组"
        )

        let sharedWorkId = "work-dlg-42"
        gateway.cloudTasks = [.init(gatewayId: try XCTUnwrap(gateway.connection?.gatewayId), deviceId: "device",
                                    request: .init(requestId: "same-work", text: "巡检", title: "巡检"),
                                    workItemId: sharedWorkId, createdAt: Date(), updatedAt: Date())]
        let merged = AmberUnifiedTaskBuilder.buildTasks(gateway: gateway, subAgentStore: subAgentStore,
                                                        taskStore: tasksStore, wakeStore: wakeStore, hubStore: hubStore)
        XCTAssertFalse((merged.running + merged.needsAttention).contains { $0.source == .cloudDialogueWorkItem(sharedWorkId) })
        XCTAssertTrue((merged.running + merged.needsAttention).contains { $0.source == .cloudTask("same-work") })

        // 4. 按「京都旅行」筛选时，即使当前 activeHubId 是小说中心，也必须命中绑定 convKyoto 的唤醒任务
        let kyotoGroups = AmberUnifiedTaskBuilder.buildTasks(
            gateway: gateway,
            subAgentStore: subAgentStore,
            taskStore: tasksStore,
            wakeStore: wakeStore,
            hubStore: hubStore,
            filterHubId: hubKyoto.id
        )
        XCTAssertEqual(kyotoGroups.scheduled.map(\.title), ["查岚山小火车余票"])
        XCTAssertTrue(kyotoGroups.running.isEmpty)

        // 5. 按「雾港深度研究」（.hubIsolated）筛选时，不得混入全局 Mac 定时或云端未绑定任务
        let isolatedGroups = AmberUnifiedTaskBuilder.buildTasks(
            gateway: gateway,
            subAgentStore: subAgentStore,
            taskStore: tasksStore,
            wakeStore: wakeStore,
            hubStore: hubStore,
            filterHubId: hubIsolated.id
        )
        XCTAssertTrue(isolatedGroups.isEmpty, "未绑定到当前 Hub 的本地/Mac/云对话任务不得因 activeHubId 被硬编码归入隔离 Hub")
        let activeTasks = allGroups.needsAttention + allGroups.running
        XCTAssertFalse(
            hubStore.subtitle(for: hubIsolated, activeTasks: activeTasks).contains("项任务"),
            "独立记忆 Hub 的副标题不得被全局未绑定任务污染"
        )
    }

    @MainActor
    func testBadgeCountsMatchBuildTasksAcrossAllSourcesWithoutMarkdownParsing() throws {
        try withTaskProjectionStores { gateway, tasks, activity, _, hub in
            let wakeDir = FileManager.default.temporaryDirectory.appendingPathComponent("BadgeCountsWake.\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: wakeDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: wakeDir) }
            let wake = IOSWakeTaskStore(fileURL: wakeDir.appendingPathComponent("wake.json"))
            let now = Date()
            // 1. Cloud tasks: running, waiting(needsAttention), failed(needsAttention), completed(needsDecision), cancelled, duplicate
            let runningWork = MacGatewayCloudWorkItem(id: "cw-run", agentId: "main", title: "云端运行",
                state: .working, progress: "执行中", updatedAtMs: 1_800_000_000_001)
            let completedDecisionWork = MacGatewayCloudWorkItem(id: "cw-dec", agentId: "main", title: "云端拍板",
                state: .completed, progress: "完成阶段1", updatedAtMs: 1_800_000_000_002)
            let cancelledWork = MacGatewayCloudWorkItem(id: "cw-can", agentId: "main", title: "云端取消",
                state: .cancelled, progress: "[待拍板] 已取消不应计入", updatedAtMs: 1_800_000_000_003)
            let doneWork = MacGatewayCloudWorkItem(id: "cw-done", agentId: "main", title: "云端完成",
                state: .completed, progress: "无需拍板", updatedAtMs: 1_800_000_000_004)
            gateway.cloudTasks = [
                MacGatewayCloudTaskRecord(gatewayId: "gw-1", deviceId: "dev-1",
                    request: .init(requestId: "r-run", text: "run", title: "云端运行"),
                    workItemId: runningWork.id,
                    detail: .init(workItem: runningWork, brief: "run", sessionArchived: false, resultMarkdown: nil),
                    createdAt: now, updatedAt: now),
                MacGatewayCloudTaskRecord(gatewayId: "gw-1", deviceId: "dev-1",
                    request: .init(requestId: "r-run-dup", text: "run", title: "云端运行重复"),
                    workItemId: runningWork.id,
                    detail: .init(workItem: runningWork, brief: "run", sessionArchived: false, resultMarkdown: nil),
                    createdAt: now, updatedAt: now),
                MacGatewayCloudTaskRecord(gatewayId: "gw-1", deviceId: "dev-1",
                    request: .init(requestId: "r-dec", text: "dec", title: "云端拍板"),
                    workItemId: completedDecisionWork.id,
                    detail: .init(workItem: completedDecisionWork, brief: "dec", sessionArchived: true,
                                  resultMarkdown: "# 结论\n- 要点一\n[待拍板] 是否发布？"),
                    createdAt: now, updatedAt: now),
                MacGatewayCloudTaskRecord(gatewayId: "gw-1", deviceId: "dev-1",
                    request: .init(requestId: "r-can", text: "can", title: "云端取消"),
                    workItemId: cancelledWork.id,
                    detail: .init(workItem: cancelledWork, brief: "can", sessionArchived: true, resultMarkdown: "[待拍板] 忽略"),
                    createdAt: now, updatedAt: now),
                MacGatewayCloudTaskRecord(gatewayId: "gw-1", deviceId: "dev-1",
                    request: .init(requestId: "r-done", text: "done", title: "云端完成"),
                    workItemId: doneWork.id,
                    detail: .init(workItem: doneWork, brief: "done", sessionArchived: true, resultMarkdown: "已完成，无需你拍板。"),
                    createdAt: now, updatedAt: now)
            ]

            // 1b. Cloud dialogue events (also exercises O(W+E) indexing + topic user title fallback)
            let page = MacGatewayCloudDialogueEventsPage(
                items: [
                    MacGatewayCloudDialogueEvent(
                        seq: 1, id: "e1", kind: .userMessage, role: "user",
                        text: "检查新发布包", topicId: "topic-rel", workItemId: nil, outcome: nil, soulRevision: nil
                    ),
                    MacGatewayCloudDialogueEvent(
                        seq: 2, id: "e2", kind: .processEvent, role: "assistant",
                        text: "正在分析", topicId: "topic-rel", workItemId: "dlg-run", outcome: nil, soulRevision: nil
                    ),
                    MacGatewayCloudDialogueEvent(
                        seq: 3, id: "e3", kind: .taskResult, role: "assistant",
                        text: "[待拍板] 请确认是否切流？", topicId: "topic-rel", workItemId: "dlg-dec", outcome: .completed, soulRevision: nil
                    ),
                    MacGatewayCloudDialogueEvent(
                        seq: 4, id: "e4", kind: .taskResult, role: "assistant",
                        text: "已全部完成\n-----BEGIN PRIVATE KEY-----\n[待拍板] 合成日志",
                        topicId: "topic-rel", workItemId: "dlg-done", outcome: .completed, soulRevision: nil
                    )
                ],
                nextCursor: 4,
                soulRevision: nil
            )
            gateway.ingestCloudDialogueEventsPage(page, requestedAfter: 0)

            // 2. Local SubAgent + 3. AdvancedTask + 4. WakeTask
            let subRun = tasks.startTask(id: "sub-run", kind: .subAgent, title: "子代理运行", objective: "跑测")
            let subApproval = tasks.startTask(id: "sub-app", kind: .subAgent, title: "子代理审批", objective: "确认")
            _ = tasks.updateTask(id: subApproval.id, status: .approvalRequired)
            activity.reconcile([
                try XCTUnwrap(IOSSubAgentActivityStore.activity(subRun)),
                try XCTUnwrap(IOSSubAgentActivityStore.activity(try XCTUnwrap(tasks.task(id: subApproval.id))))
            ])

            let execFail = tasks.startTask(id: "exec-fail", kind: .remoteCommand, title: "远程失败", objective: "SSH")
            _ = tasks.updateTask(id: execFail.id, status: .failed, error: "超时", retryable: true)
            let councilFail = tasks.startTask(id: "council-fail", kind: .modelCouncil, title: "议会失败", objective: "讨论")
            _ = tasks.updateTask(id: councilFail.id, status: .failed, error: "空回复", retryable: true)

            _ = try wake.schedule(
                conversationID: UUID().uuidString.lowercased(), sourceRunID: "run-1",
                origin: IOSWakeOrigin(userMessageID: "m1", userText: "定时检查"),
                title: "定时检查", prompt: "检查", fireAt: now.addingTimeInterval(3600),
                event: nil, requiresForeground: false, requestID: "w1"
            )

            let prevProbe = ChatRenderProbe.enabled
            ChatRenderProbe.enabled = true
            ChatRenderProbe.reset()
            defer { ChatRenderProbe.enabled = prevProbe }

            let badge = AmberUnifiedTaskBuilder.badgeCounts(
                gateway: gateway,
                subAgentStore: activity,
                taskStore: tasks,
                wakeStore: wake
            )
            let summaryParsesDuringBadge = ChatRenderProbe.counts["task-summary-parse"]?.values.reduce(0, +) ?? 0
            XCTAssertEqual(summaryParsesDuringBadge, 0, "轻量角标计数不得触发 Markdown 摘要抽取")

            let groups = AmberUnifiedTaskBuilder.buildTasks(
                gateway: gateway,
                subAgentStore: activity,
                taskStore: tasks,
                wakeStore: wake,
                hubStore: hub
            )
            XCTAssertEqual(badge.active, groups.activeCount, "角标 active 数必须与任务面板 running+scheduled 100% 一致")
            XCTAssertEqual(badge.needsAttention, groups.needsAttention.count, "角标 needsAttention 数必须与任务面板等你处理组 100% 一致")
            XCTAssertEqual(badge.total, groups.activeCount + groups.needsAttention.count)

            let dlgRunItem = try XCTUnwrap(groups.running.first { $0.id == "cloud-dialogue:dlg-run" })
            XCTAssertEqual(dlgRunItem.title, "检查新发布包", "O(W+E) topic 索引应回退命中同 topic 首条 userMessage 作为标题")
        }
    }

    @MainActor
    func testBottomSwitcherTaskBadgeViewIsolatesParentRedrawsFromTaskBuilder() async throws {
        try await withTaskProjectionStoresAsync { gateway, tasks, activity, _, _ in
            struct DragHarness: View {
                var dragTick: Int
                let gateway: MacGatewayStore
                let activity: IOSSubAgentActivityStore

                var body: some View {
                    HStack {
                        Text("\(dragTick)")
                        AmberDuetTaskBadgeView(
                            gateway: gateway,
                            subAgentStore: activity
                        )
                        .equatable()
                    }
                }
            }

            let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
            let window = UIWindow(windowScene: scene)
            window.frame = CGRect(x: 0, y: 0, width: 320, height: 80)
            defer {
                window.isHidden = true
                window.rootViewController = nil
            }

            let host = UIHostingController(rootView: DragHarness(dragTick: 0, gateway: gateway, activity: activity))
            window.rootViewController = host
            window.makeKeyAndVisible()
            window.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(80))

            let prevProbe = ChatRenderProbe.enabled
            ChatRenderProbe.enabled = true
            ChatRenderProbe.reset()
            defer { ChatRenderProbe.enabled = prevProbe }

            // 模拟底栏拖动逐帧触发父视图 body 重算
            for tick in 1...8 {
                host.rootView = DragHarness(dragTick: tick, gateway: gateway, activity: activity)
                host.view.setNeedsLayout()
                host.view.layoutIfNeeded()
                try await Task.sleep(for: .milliseconds(16))
            }

            let taskBuilderCalls = ChatRenderProbe.counts["task-builder"]?.values.reduce(0, +) ?? 0
            let badgeBodyCallsDuringDrag = ChatRenderProbe.counts["duet-task-badge-body"]?.values.reduce(0, +) ?? 0
            XCTAssertEqual(taskBuilderCalls, 0, "底栏拖动期间不得触发 AmberUnifiedTaskBuilder.buildTasks")
            XCTAssertEqual(badgeBodyCallsDuringDrag, 0, "无关拖动重绘不得导致独立角标叶子 View 重算")

            // 任务状态真正变化时，叶子 View 必须响应 @Observable 变更并重算
            let running = tasks.startTask(id: "badge-live-1", kind: .subAgent, title: "后台任务", objective: "执行")
            activity.reconcile([try XCTUnwrap(IOSSubAgentActivityStore.activity(running))])
            try await Task.sleep(for: .milliseconds(100))
            window.layoutIfNeeded()

            let badgeBodyCallsAfterMutation = ChatRenderProbe.counts["duet-task-badge-body"]?.values.reduce(0, +) ?? 0
            XCTAssertGreaterThan(badgeBodyCallsAfterMutation, 0, "任务状态变化时独立角标叶子 View 必须正常刷新")
            XCTAssertEqual(
                ChatRenderProbe.counts["task-builder"]?.values.reduce(0, +) ?? 0,
                0,
                "角标刷新应走轻量 badgeCounts，而非完整 buildTasks"
            )
        }
    }

    private func withTaskProjectionStoresAsync(
        _ body: (MacGatewayStore, IOSAdvancedTaskStore, IOSSubAgentActivityStore, IOSWakeTaskStore, AmberHubStore) async throws -> Void
    ) async throws {
        let suite = "TaskOwnershipAsync.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let tasks = IOSAdvancedTaskStore(userDefaults: defaults)
        let activity = IOSSubAgentActivityStore(tasks: tasks, defaults: defaults, loadRuns: { [] })
        try await body(
            MacGatewayStore(defaults: defaults),
            tasks,
            activity,
            IOSWakeTaskStore(fileURL: directory.appendingPathComponent("wake.json")),
            AmberHubStore(defaults: defaults)
        )
    }

    // MARK: - Wave 3-A3: Leaf Drag Isolation, Sanitization LRU Cache, Lightweight Hub Subtitles & Panel Equatable

    @MainActor
    func testInlineDuetPanelDragScopeIsolatesParentAndPanelCardsFromDragFrames() async throws {
        try await withTaskProjectionStoresAsync { gateway, tasks, activity, wake, hub in
            struct DragIsolationHarness: View {
                let dragState: InlineDuetPanelDragState
                let gateway: MacGatewayStore
                let activity: IOSSubAgentActivityStore
                let tasks: IOSAdvancedTaskStore
                let wake: IOSWakeTaskStore
                let hub: AmberHubStore

                var body: some View {
                    let _ = ChatRenderProbe.record("drag-harness-parent-body")
                    InlineDuetPanelDragScope(dragState: dragState) { state in
                        let _ = ChatRenderProbe.record("drag-harness-scope-content")
                        AmberDuetTaskCenterCard(
                            gateway: gateway,
                            subAgentStore: activity,
                            taskStore: tasks,
                            wakeStore: wake,
                            hubStore: hub,
                            onOpenFullTaskBoard: {},
                            onHeaderDragChanged: { state.update(translation: $0.translation) },
                            onHeaderDragEnded: {
                                state.end(
                                    translationY: $0.translation.height,
                                    predictedEndTranslationY: $0.predictedEndTranslation.height,
                                    onDismiss: {}
                                )
                            }
                        )
                        .equatable()
                    }
                }
            }

            let dragState = InlineDuetPanelDragState()
            let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
            let window = UIWindow(windowScene: scene)
            window.frame = CGRect(x: 0, y: 0, width: 393, height: 520)
            defer {
                window.isHidden = true
                window.rootViewController = nil
            }

            let host = UIHostingController(rootView: DragIsolationHarness(
                dragState: dragState,
                gateway: gateway,
                activity: activity,
                tasks: tasks,
                wake: wake,
                hub: hub
            ))
            window.rootViewController = host
            window.makeKeyAndVisible()
            window.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(80))

            let prevProbe = ChatRenderProbe.enabled
            ChatRenderProbe.enabled = true
            ChatRenderProbe.reset()
            defer { ChatRenderProbe.enabled = prevProbe }

            // 模拟 10 帧垂直下拉拖动 + 回弹取消
            for step in 1...10 {
                dragState.update(translation: CGSize(width: 2, height: CGFloat(step * 12)))
                window.layoutIfNeeded()
                try await Task.sleep(for: .milliseconds(16))
            }
            XCTAssertEqual(dragState.offsetY, 120, accuracy: 0.01)

            var didDismissOnSmallDrag = false
            dragState.end(translationY: 30, predictedEndTranslationY: 40) {
                didDismissOnSmallDrag = true
            }
            XCTAssertFalse(didDismissOnSmallDrag, "未越过关闭阈值松手应回弹而非关闭")
            XCTAssertEqual(dragState.offsetY, 0, accuracy: 0.01)

            var didDismissOnThreshold = false
            dragState.update(translation: CGSize(width: 0, height: 150))
            dragState.end(translationY: 150, predictedEndTranslationY: 220) {
                didDismissOnThreshold = true
            }
            XCTAssertTrue(didDismissOnThreshold, "越过下拉阈值应触发关闭回调")
            XCTAssertEqual(dragState.offsetY, 0, accuracy: 0.01)

            window.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(30))

            let parentBodies = ChatRenderProbe.counts["drag-harness-parent-body"]?.values.reduce(0, +) ?? 0
            let scopeContents = ChatRenderProbe.counts["drag-harness-scope-content"]?.values.reduce(0, +) ?? 0
            let panelBodies = ChatRenderProbe.counts["panel-tasks-body"]?.values.reduce(0, +) ?? 0
            let taskBuilders = ChatRenderProbe.counts["task-builder"]?.values.reduce(0, +) ?? 0
            XCTAssertEqual(parentBodies, 0, "拖动偏移变化不得使父视图 body 失效")
            XCTAssertEqual(scopeContents, 0, "拖动偏移仅由叶子 modifier 读取，不得重算面板内容闭包")
            XCTAssertEqual(panelBodies, 0, "拖动期间任务面板卡 body 不得重算")
            XCTAssertEqual(taskBuilders, 0, "拖动期间不得触发 AmberUnifiedTaskBuilder.buildTasks")
        }
    }

    @MainActor
    func testSanitizedDialogueTaskTextLRUCacheMatchesDirectRedactionAndEvictsOldest() {
        AmberUnifiedTaskBuilder.resetSanitizedDialogueTaskTextCacheForTesting()
        let prevProbe = ChatRenderProbe.enabled
        ChatRenderProbe.enabled = true
        ChatRenderProbe.reset()
        defer {
            ChatRenderProbe.enabled = prevProbe
            AmberUnifiedTaskBuilder.resetSanitizedDialogueTaskTextCacheForTesting()
        }

        let samples = [
            "",
            "普通状态更新，无需脱敏",
            "正在使用 Authorization: Bearer sk-live-secret-99887766 访问接口",
            #"{"structured_summary":{"formatted_summary":"已完成检查，api_key=sk-live-secret-11223344"}}"#
        ]
        for sample in samples {
            let expected = IOSContextCompactionFidelity.redactCredentials(
                IOSSubAgentOutputProjection.sanitizeAssistantDisplayTextIfEnvelope(sample)
            )
            XCTAssertEqual(AmberUnifiedTaskBuilder.sanitizedDialogueTaskText(sample), expected)
        }

        let missesAfterFirstPass = ChatRenderProbe.counts["task-dialogue-sanitize"]?.values.reduce(0, +) ?? 0
        XCTAssertEqual(missesAfterFirstPass, 3, "空串短路，3 条非空样本各执行 1 次脱敏")

        for sample in samples {
            let expected = IOSContextCompactionFidelity.redactCredentials(
                IOSSubAgentOutputProjection.sanitizeAssistantDisplayTextIfEnvelope(sample)
            )
            XCTAssertEqual(AmberUnifiedTaskBuilder.sanitizedDialogueTaskText(sample), expected)
        }
        let missesAfterSecondPass = ChatRenderProbe.counts["task-dialogue-sanitize"]?.values.reduce(0, +) ?? 0
        XCTAssertEqual(missesAfterSecondPass, missesAfterFirstPass, "重复脱敏相同字符串必须命中 LRU 缓存")

        // 验证有界 LRU：填满容量并刷新最早键 k0，再插入新键应淘汰未访问的 k1 而保留 k0
        AmberUnifiedTaskBuilder.resetSanitizedDialogueTaskTextCacheForTesting()
        ChatRenderProbe.reset()
        let capacity = AmberUnifiedTaskBuilder.sanitizedDialogueTextCacheCapacity
        for idx in 0..<capacity {
            _ = AmberUnifiedTaskBuilder.sanitizedDialogueTaskText("lru-entry-\(idx)")
        }
        let afterFillMisses = ChatRenderProbe.counts["task-dialogue-sanitize"]?.values.reduce(0, +) ?? 0
        XCTAssertEqual(afterFillMisses, capacity)

        // 访问 k0 使其成为 MRU
        _ = AmberUnifiedTaskBuilder.sanitizedDialogueTaskText("lru-entry-0")
        XCTAssertEqual(ChatRenderProbe.counts["task-dialogue-sanitize"]?.values.reduce(0, +) ?? 0, afterFillMisses)

        // 插入溢出键，淘汰 LRU 的 k1
        _ = AmberUnifiedTaskBuilder.sanitizedDialogueTaskText("lru-entry-overflow")
        XCTAssertEqual(ChatRenderProbe.counts["task-dialogue-sanitize"]?.values.reduce(0, +) ?? 0, afterFillMisses + 1)

        // k0 仍在缓存中（无新增 miss）
        _ = AmberUnifiedTaskBuilder.sanitizedDialogueTaskText("lru-entry-0")
        XCTAssertEqual(ChatRenderProbe.counts["task-dialogue-sanitize"]?.values.reduce(0, +) ?? 0, afterFillMisses + 1)

        // k1 已被淘汰（产生 1 次 miss）
        _ = AmberUnifiedTaskBuilder.sanitizedDialogueTaskText("lru-entry-1")
        XCTAssertEqual(ChatRenderProbe.counts["task-dialogue-sanitize"]?.values.reduce(0, +) ?? 0, afterFillMisses + 2)
    }

    @MainActor
    func testHubActiveTaskSummaryMatchesFullSubtitleAcrossAllSourcesWithoutTaskBuilder() throws {
        try withTaskProjectionStores { gateway, tasks, activity, _, hub in
            let wakeDir = FileManager.default.temporaryDirectory.appendingPathComponent("HubSummaryWake.\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: wakeDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: wakeDir) }
            let wake = IOSWakeTaskStore(fileURL: wakeDir.appendingPathComponent("wake.json"))
            let now = Date()

            let activeConvId = UUID().uuidString.lowercased()
            let secondaryConvId = UUID().uuidString.lowercased()
            let isolatedConvId = UUID().uuidString.lowercased()

            let hubActive = hub.createHub(
                title: "主工作中心",
                memoryPolicy: .sharedWithGlobal,
                conversationIds: [activeConvId],
                memoryCountHint: 5,
                makeActive: true
            )
            let hubLocalOnly = hub.createHub(
                title: "本地研究",
                memoryPolicy: .sharedWithGlobal,
                conversationIds: [secondaryConvId],
                documentCountHint: 2,
                makeActive: false
            )
            let hubIsolated = hub.createHub(
                title: "隔离沙箱",
                memoryPolicy: .hubIsolated,
                conversationIds: [isolatedConvId],
                documentCountHint: 3,
                makeActive: false
            )
            let hubOverride = hub.createHub(
                title: "覆盖摘要",
                memoryPolicy: .sharedWithGlobal,
                statusSummaryOverride: "自定义副标题",
                makeActive: false
            )
            hub.selectHub(hubActive.id)

            // 1. Unbound running cloud work item (should attach to active shared hub as cloud running, never to isolated hub)
            let cloudWork = MacGatewayCloudWorkItem(id: "cw-hub-1", agentId: "main", title: "云端训练",
                state: .working, progress: "第 2 轮", updatedAtMs: 1_800_000_000_010)
            gateway.cloudTasks = [
                MacGatewayCloudTaskRecord(gatewayId: "gw-hub", deviceId: "dev-1",
                    request: .init(requestId: "req-cloud-1", text: "训练", title: "云端训练"),
                    workItemId: cloudWork.id,
                    detail: .init(workItem: cloudWork, brief: "训练", sessionArchived: false, resultMarkdown: nil),
                    createdAt: now, updatedAt: now)
            ]

            // 2. Cloud dialogue work item (completed, should NOT be counted as active)
            let page = MacGatewayCloudDialogueEventsPage(
                items: [
                    MacGatewayCloudDialogueEvent(
                        seq: 1, id: "ev-hub-1", kind: .taskResult, role: "assistant",
                        text: "已全部完成，无需拍板。", topicId: "t1", workItemId: "dlg-done-1",
                        outcome: .completed, soulRevision: nil
                    )
                ],
                nextCursor: 1,
                soulRevision: nil
            )
            gateway.ingestCloudDialogueEventsPage(page, requestedAfter: 0)

            // 3. Local subAgent bound to hubLocalOnly (running)
            let subLocal = tasks.startTask(
                id: "sub-local-1",
                kind: .subAgent,
                title: "文献整理",
                objective: "梳理要点",
                metadata: ["source_conversation_id": secondaryConvId]
            )
            activity.reconcile([try XCTUnwrap(IOSSubAgentActivityStore.activity(subLocal))])

            // 4. Local execution task bound to hubIsolated (needsAttention via retryable failed)
            let execIso = tasks.startTask(
                id: "exec-iso-1",
                kind: .remoteCommand,
                title: "隔离脚本",
                objective: "校验",
                metadata: ["source_conversation_id": isolatedConvId]
            )
            _ = tasks.updateTask(id: execIso.id, status: .failed, error: "超时", retryable: true)

            // 5. Scheduled wake task bound to hubLocalOnly (scheduled, must NOT count toward running+needsAttention)
            _ = try wake.schedule(
                conversationID: secondaryConvId,
                sourceRunID: "run-w",
                origin: IOSWakeOrigin(userMessageID: "mw", userText: "定时核对"),
                title: "定时核对",
                prompt: "核对",
                fireAt: now.addingTimeInterval(3600),
                event: nil,
                requiresForeground: false,
                requestID: "req-wake-hub"
            )

            let prevProbe = ChatRenderProbe.enabled
            ChatRenderProbe.enabled = true
            ChatRenderProbe.reset()
            defer { ChatRenderProbe.enabled = prevProbe }

            let summary = AmberUnifiedTaskBuilder.hubActiveTaskSummary(
                gateway: gateway,
                subAgentStore: activity,
                taskStore: tasks,
                wakeStore: wake,
                hubStore: hub
            )
            XCTAssertEqual(ChatRenderProbe.counts["task-builder"]?.values.reduce(0, +) ?? 0, 0,
                           "轻量中心副标题路径不得调用 buildTasks")
            XCTAssertEqual(ChatRenderProbe.counts["task-summary-parse"]?.values.reduce(0, +) ?? 0, 0,
                           "轻量中心副标题路径不得触发 Markdown 摘要解析")

            let fullGroups = AmberUnifiedTaskBuilder.buildTasks(
                gateway: gateway,
                subAgentStore: activity,
                taskStore: tasks,
                wakeStore: wake,
                hubStore: hub
            )
            let fullActiveTasks = fullGroups.needsAttention + fullGroups.running

            for item in [hubActive, hubLocalOnly, hubIsolated, hubOverride] {
                let lightweightSubtitle = hub.subtitle(for: item, activeTaskSummary: summary)
                let fullSubtitle = hub.subtitle(for: item, activeTasks: fullActiveTasks)
                XCTAssertEqual(lightweightSubtitle, fullSubtitle, "Hub \(item.title) 轻量副标题必须与全量路径完全一致")
            }
            XCTAssertTrue(hub.subtitle(for: hubActive, activeTaskSummary: summary).contains("1 项云端运行中"))
            XCTAssertTrue(hub.subtitle(for: hubLocalOnly, activeTaskSummary: summary).contains("1 项任务"))
            XCTAssertTrue(hub.subtitle(for: hubIsolated, activeTaskSummary: summary).contains("1 项任务"))
            XCTAssertEqual(hub.subtitle(for: hubOverride, activeTaskSummary: summary), "自定义副标题")
        }
    }

    @MainActor
    func testDuetPanelCardsEquatableIsolatesParentRedrawsAndPreservesStoreUpdates() async throws {
        try await withTaskProjectionStoresAsync { gateway, tasks, activity, wake, hub in
            let suite = "DuetPanelEquatable.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer {
                defaults.removePersistentDomain(forName: suite)
                try? FileManager.default.removeItem(at: dir)
            }

            let conversations = IOSConversationStore(baseDirectory: dir, subagentConversationIDsProvider: { [] })
            let otherGateway = MacGatewayStore(defaults: defaults)
            let inbox = AmberIntentInboxStore(userDefaults: defaults)
            let otherInbox = AmberIntentInboxStore(userDefaults: defaults)

            // 1. Direct Equatable semantics: ignore closures, never miss visible state or store identity.
            let tasksCardA = AmberDuetTaskCenterCard(
                gateway: gateway,
                subAgentStore: activity,
                taskStore: tasks,
                wakeStore: wake,
                hubStore: hub,
                intentInboxStore: inbox,
                isEmbeddedInModalSheet: false,
                onOpenFullTaskBoard: { _ = 1 },
                onDismissPanel: { _ = 1 }
            )
            let tasksCardSameDataDifferentClosures = AmberDuetTaskCenterCard(
                gateway: gateway,
                subAgentStore: activity,
                taskStore: tasks,
                wakeStore: wake,
                hubStore: hub,
                intentInboxStore: inbox,
                isEmbeddedInModalSheet: false,
                onOpenFullTaskBoard: { _ = 2 },
                onDismissPanel: { _ = 2 }
            )
            let tasksCardDifferentModalFlag = AmberDuetTaskCenterCard(
                gateway: gateway,
                subAgentStore: activity,
                taskStore: tasks,
                wakeStore: wake,
                hubStore: hub,
                intentInboxStore: inbox,
                isEmbeddedInModalSheet: true,
                onOpenFullTaskBoard: {}
            )
            let tasksCardDifferentStore = AmberDuetTaskCenterCard(
                gateway: gateway,
                subAgentStore: activity,
                taskStore: tasks,
                wakeStore: wake,
                hubStore: hub,
                intentInboxStore: otherInbox,
                isEmbeddedInModalSheet: false,
                onOpenFullTaskBoard: {}
            )
            XCTAssertEqual(tasksCardA, tasksCardSameDataDifferentClosures)
            XCTAssertNotEqual(tasksCardA, tasksCardDifferentModalFlag)
            XCTAssertNotEqual(tasksCardA, tasksCardDifferentStore)

            let hubsCardA = AmberDuetHubsCard(
                hubStore: hub,
                conversationStore: conversations,
                gateway: gateway,
                subAgentStore: activity,
                taskStore: tasks,
                wakeStore: wake,
                onDismissPanel: { _ = 1 }
            )
            let hubsCardSameDataDifferentClosures = AmberDuetHubsCard(
                hubStore: hub,
                conversationStore: conversations,
                gateway: gateway,
                subAgentStore: activity,
                taskStore: tasks,
                wakeStore: wake,
                onDismissPanel: { _ = 2 }
            )
            let hubsCardDifferentGateway = AmberDuetHubsCard(
                hubStore: hub,
                conversationStore: conversations,
                gateway: otherGateway,
                subAgentStore: activity,
                taskStore: tasks,
                wakeStore: wake
            )
            XCTAssertEqual(hubsCardA, hubsCardSameDataDifferentClosures)
            XCTAssertNotEqual(hubsCardA, hubsCardDifferentGateway)

            // 2. Host Hubs card with .equatable(): unrelated parent redraws must not re-run panel-hubs-body
            //    or task-builder, while hubStore mutation must still refresh it.
            _ = hub.createHub(title: "测试中心", makeActive: true)

            struct HubsEquatableHarness: View {
                var tick: Int
                let hub: AmberHubStore
                let conversations: IOSConversationStore
                let gateway: MacGatewayStore
                let activity: IOSSubAgentActivityStore
                let tasks: IOSAdvancedTaskStore
                let wake: IOSWakeTaskStore

                var body: some View {
                    VStack {
                        Text("\(tick)")
                        AmberDuetHubsCard(
                            hubStore: hub,
                            conversationStore: conversations,
                            gateway: gateway,
                            subAgentStore: activity,
                            taskStore: tasks,
                            wakeStore: wake,
                            onDismissPanel: { _ = tick }
                        )
                        .equatable()
                    }
                }
            }

            let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
            let window = UIWindow(windowScene: scene)
            window.frame = CGRect(x: 0, y: 0, width: 393, height: 520)
            defer {
                window.isHidden = true
                window.rootViewController = nil
            }

            let host = UIHostingController(rootView: HubsEquatableHarness(
                tick: 0, hub: hub, conversations: conversations,
                gateway: gateway, activity: activity, tasks: tasks, wake: wake
            ))
            window.rootViewController = host
            window.makeKeyAndVisible()
            window.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(80))

            let prevProbe = ChatRenderProbe.enabled
            ChatRenderProbe.enabled = true
            ChatRenderProbe.reset()
            defer { ChatRenderProbe.enabled = prevProbe }

            for tick in 1...6 {
                host.rootView = HubsEquatableHarness(
                    tick: tick, hub: hub, conversations: conversations,
                    gateway: gateway, activity: activity, tasks: tasks, wake: wake
                )
                host.view.setNeedsLayout()
                host.view.layoutIfNeeded()
                try await Task.sleep(for: .milliseconds(16))
            }

            XCTAssertEqual(ChatRenderProbe.counts["panel-hubs-body"]?.values.reduce(0, +) ?? 0, 0,
                           "父视图无关重绘不得穿透 Equatable 重算中心面板卡")
            XCTAssertEqual(ChatRenderProbe.counts["task-builder"]?.values.reduce(0, +) ?? 0, 0,
                           "中心面板卡渲染路径不得调用全量 buildTasks")

            _ = hub.createHub(title: "新增中心", makeActive: false)
            try await Task.sleep(for: .milliseconds(100))
            window.layoutIfNeeded()

            XCTAssertGreaterThan(ChatRenderProbe.counts["panel-hubs-body"]?.values.reduce(0, +) ?? 0, 0,
                                 "Observed hubStore 变更时中心面板卡必须正常刷新")
            XCTAssertEqual(ChatRenderProbe.counts["task-builder"]?.values.reduce(0, +) ?? 0, 0,
                           "中心面板卡刷新时仍应走轻量 hubActiveTaskSummary，不调用 buildTasks")

            // 3. Host Tasks card with .equatable(): unrelated parent redraws must not re-run panel-tasks-body
            //    or buildTasks, while subAgentStore mutation must still refresh it.
            struct TasksEquatableHarness: View {
                var tick: Int
                let hub: AmberHubStore
                let gateway: MacGatewayStore
                let activity: IOSSubAgentActivityStore
                let tasks: IOSAdvancedTaskStore
                let wake: IOSWakeTaskStore
                let inbox: AmberIntentInboxStore

                var body: some View {
                    VStack {
                        Text("\(tick)")
                        AmberDuetTaskCenterCard(
                            gateway: gateway,
                            subAgentStore: activity,
                            taskStore: tasks,
                            wakeStore: wake,
                            hubStore: hub,
                            intentInboxStore: inbox,
                            onOpenFullTaskBoard: { _ = tick },
                            onDismissPanel: { _ = tick }
                        )
                        .equatable()
                    }
                }
            }

            let tasksHost = UIHostingController(rootView: TasksEquatableHarness(
                tick: 0, hub: hub, gateway: gateway, activity: activity, tasks: tasks, wake: wake, inbox: inbox
            ))
            window.rootViewController = tasksHost
            window.makeKeyAndVisible()
            window.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(80))

            ChatRenderProbe.reset()
            for tick in 1...6 {
                tasksHost.rootView = TasksEquatableHarness(
                    tick: tick, hub: hub, gateway: gateway, activity: activity, tasks: tasks, wake: wake, inbox: inbox
                )
                tasksHost.view.setNeedsLayout()
                tasksHost.view.layoutIfNeeded()
                try await Task.sleep(for: .milliseconds(16))
            }

            XCTAssertEqual(ChatRenderProbe.counts["panel-tasks-body"]?.values.reduce(0, +) ?? 0, 0,
                           "父视图无关重绘不得穿透 Equatable 重算任务面板卡")
            XCTAssertEqual(ChatRenderProbe.counts["task-builder"]?.values.reduce(0, +) ?? 0, 0,
                           "父视图无关重绘期间不得触发 buildTasks")

            let liveSub = tasks.startTask(id: "tasks-card-live-1", kind: .subAgent, title: "刷新任务", objective: "验证观察")
            activity.reconcile([try XCTUnwrap(IOSSubAgentActivityStore.activity(liveSub))])
            try await Task.sleep(for: .milliseconds(100))
            window.layoutIfNeeded()

            XCTAssertGreaterThan(ChatRenderProbe.counts["panel-tasks-body"]?.values.reduce(0, +) ?? 0, 0,
                                 "Observed subAgentStore 变更时任务面板卡必须正常刷新")
        }
    }

    @MainActor
    func testInlineDuetPanelsOverlaySuggestionStripWithoutPushingItUp() async throws {
        let suite = "InlinePanelSuggestionOverlay.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }

        let settings = SettingsStore(userDefaults: defaults)
        let shared = IOSSharedSettingsStore(userDefaults: defaults)
        let provider = shared.addProvider(IosSettingsMutations.shared.buildOpenAIProvider(
            name: "Synthetic", apiKey: "synthetic-key", baseUrl: "https://example.invalid/v1",
            modelName: "Synthetic", modelId: "synthetic-model"))
        shared.setCurrentChatModelId(try XCTUnwrap(provider.models.first).id.description())
        let conversations = IOSConversationStore(baseDirectory: directory, subagentConversationIDsProvider: { [] })
        await conversations.bootstrap()
        if let conv = conversations.currentConversation {
            await conversations.renameConversation(id: conv.id, title: "黄仁勋听证会荒诞质询")
        }
        let model = ChatViewModel(settingsStore: settings, sharedSettings: shared, autoGenerateResponses: false)
        model.conversationStore = conversations
        model.reloadFromStore()
        let testSuggestions = [
            "所以肯尼迪问的婚外情那事后来咋样了",
            "这福尔摩斯那句是啥意思",
            "帮我顺着刚才的思路再展开说说"
        ]

        let hubs = AmberHubStore.shared
        let previousHubs = hubs.hubs
        hubs.hubs = (1...6).map { AmberHubItem(id: "synthetic-overlay-\($0)", title: "合成中心 \($0)") }
        MacGatewayStore.shared.loadBoardFixture()
        defer {
            hubs.hubs = previousHubs
            MacGatewayStore.shared.resetBoardFixtureForTesting()
        }

        var panelFrame = CGRect.null
        ChatTopBarLayout.onPanelFrameForTesting = { panelFrame = $0 }
        defer { ChatTopBarLayout.onPanelFrameForTesting = nil }

        let screenshotDir = ProcessInfo.processInfo.environment["AMBER_PANEL_OVERLAY_SCREENSHOT_DIR"]
        if let screenshotDir, !screenshotDir.isEmpty {
            try? FileManager.default.createDirectory(atPath: screenshotDir, withIntermediateDirectories: true)
        }

        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousKey = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        window.frame = scene.screen.bounds
        if screenshotDir != nil {
            window.overrideUserInterfaceStyle = .dark
        }
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previousKey?.makeKey()
        }

        func findScrollViews(_ view: UIView) -> [UIScrollView] {
            var result: [UIScrollView] = []
            if let sv = view as? UIScrollView { result.append(sv) }
            for sub in view.subviews { result.append(contentsOf: findScrollViews(sub)) }
            return result
        }

        func mount(tab: AmberDuetModeTab, screenshotName: String? = nil) async throws -> (suggestionFrame: CGRect, panel: CGRect) {
            panelFrame = .null
            var composer = ChatComposerLocalState()
            composer.activeDuetTab = tab
            let root = ChatView(
                settingsStore: settings,
                sharedSettings: shared,
                viewModel: model,
                initialComposerState: composer
            )
            .environment(conversations)
            .environment(ConversationActivityCenter(conversationStore: conversations))
            .environment(RouterPath())

            let host = UIHostingController(rootView: root)
            window.rootViewController = host
            window.makeKeyAndVisible()
            window.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(250))
            model.currentRun.state.messages = [
                UIMessage.companion.user(prompt: "刚才那段听证会里，参议员和黄仁勋到底在争什么？"),
                UIMessage.companion.assistant(prompt: "核心争点其实不在技术本身，而在对方拿一个外行假设反复追问，结果被黄仁勋当场拆解了。")
            ]
            model.bumpMessageRevision(reason: .initialLoad)
            model.chatSuggestions = testSuggestions
            try await Task.sleep(for: .milliseconds(400))
            host.view.layoutIfNeeded()

            if let screenshotDir, !screenshotDir.isEmpty, let screenshotName {
                let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
                    window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
                }
                if let data = image.pngData() {
                    let outURL = URL(fileURLWithPath: screenshotDir).appendingPathComponent(screenshotName)
                    try data.write(to: outURL)
                }
            }

            let suggestionScroll = try XCTUnwrap(
                findScrollViews(host.view).first { sv in
                    let frame = sv.convert(sv.bounds, to: window)
                    return frame.height >= 24 && frame.height <= 80 && frame.width >= window.bounds.width - 2
                },
                "Expected ChatSuggestionStrip scroll view to remain mounted in \(tab.rawValue) tab"
            )
            return (suggestionScroll.convert(suggestionScroll.bounds, to: window), panelFrame)
        }

        // Warm mount once so environment owners settle.
        _ = try await mount(tab: .chat)
        let chatResult = try await mount(tab: .chat, screenshotName: "panel-overlay-chat-tab.png")
        XCTAssertGreaterThan(
            chatResult.suggestionFrame.minY,
            window.bounds.height * 0.65,
            "In .chat tab, ChatSuggestionStrip must sit above the bottom composer"
        )

        for (tab, fileName) in [(AmberDuetModeTab.tasks, "panel-overlay-tasks-open.png"), (.hubs, "panel-overlay-hubs-open.png")] {
            let result = try await mount(tab: tab, screenshotName: fileName)
            XCTAssertFalse(result.panel.isNull, "Panel frame must be measured in \(tab.rawValue) tab")
            XCTAssertGreaterThan(result.panel.height, 300, "Inline \(tab.rawValue) panel must expand to full sheet height")
            XCTAssertLessThanOrEqual(
                abs(result.suggestionFrame.minY - chatResult.suggestionFrame.minY),
                4.0,
                "Suggestion strip must stay in place when \(tab.rawValue) panel opens (chat=\(chatResult.suggestionFrame.minY), \(tab.rawValue)=\(result.suggestionFrame.minY))"
            )
            XCTAssertLessThan(
                result.panel.minY,
                result.suggestionFrame.minY - 100,
                "Inline \(tab.rawValue) panel top (\(result.panel.minY)) must rise well above suggestion strip (\(result.suggestionFrame.minY)) and cover it"
            )
            XCTAssertGreaterThanOrEqual(
                result.panel.maxY,
                result.suggestionFrame.maxY,
                "Inline \(tab.rawValue) panel bottom (\(result.panel.maxY)) must cover suggestion strip bottom (\(result.suggestionFrame.maxY))"
            )
        }
    }
}
