import XCTest
@preconcurrency import GatewayCore
@testable import AmberMac
#if !AMBER_MAC_PREVIEW
import AppKit
import SwiftUI
#endif

@MainActor
final class DesktopContinuousWorkTests: XCTestCase {
    private final class StubTextProvider: DesktopTextProvider {
        func start(
            configuration: DesktopProviderConfiguration,
            apiKey: String,
            messages: [DesktopMessage],
            responseID: UUID
        ) throws -> DesktopGeneration {
            DesktopGeneration()
        }
    }

    @MainActor
    private final class StubWatchSource: DesktopWatchSource {
        var value: DesktopWatchReceipt?
        var enqueued: [DesktopWatchReceipt.Request] = []

        func receipt(for job: DesktopWatchBinding) -> DesktopWatchReceipt? { value }
        func enqueue(_ request: DesktopWatchReceipt.Request, for watch: DesktopTaskWatch) {
            enqueued.append(request)
        }
    }

    private func makeIsolatedWorkspace(
        tempDir: URL,
        watchSource: StubWatchSource = StubWatchSource(),
        clock: @escaping () -> Date = Date.init
    ) async throws -> (
        workspace: DesktopWorkspace,
        watches: DesktopTaskWatches,
        scheduler: DesktopScheduler,
        origin: UUID
    ) {
        let suiteName = "amber.test.continuous.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        let settings = DesktopSettings(defaults: defaults, credentials: DesktopMemoryCredentials())
        let conversation = DesktopConversation(
            title: "持续工作隔离测试",
            messages: [DesktopMessage(role: .user, text: "帮我盯住这次构建并在需要拍板时提醒我")]
        )
        let tasks = DesktopAgentTasks(directory: tempDir.appendingPathComponent("journal"), defaults: defaults)
        tasks.toolsEnabled = true
        let decisions = DesktopWorkDecisionStore(directory: tempDir.appendingPathComponent("schedules"), clock: clock)
        let workspace = DesktopWorkspace(
            settings: settings,
            storage: DesktopMemoryConversationStorage([conversation]),
            provider: StubTextProvider(),
            initialConversations: [conversation],
            files: DesktopWorkspaceFiles(
                directory: tempDir.appendingPathComponent("workspaces"),
                locationsFile: tempDir.appendingPathComponent("locations.json")
            ),
            agentTasks: tasks,
            workDecisions: decisions
        )
        await workspace.waitUntilLoaded()
        await tasks.waitUntilLoaded()
        workspace.select(conversation.id)
        workspace.primaryConversationID = conversation.id

        let scheduler = DesktopScheduler(
            store: DesktopScheduleStore(directory: tempDir.appendingPathComponent("schedules")),
            defaults: defaults,
            runner: { _, slot in DesktopScheduleRunRecord(scheduledFor: slot, startedAt: clock(), status: .completed) },
            timerEnabled: false
        )
        await scheduler.waitUntilLoaded()
        workspace.scheduler = scheduler

        let watches = DesktopTaskWatches(
            directory: tempDir.appendingPathComponent("schedules"),
            deviceID: "mac-local-test",
            tasks: tasks,
            source: watchSource,
            clock: clock
        )
        workspace.attachTaskWatches(watches)
        return (workspace, watches, scheduler, conversation.id)
    }

    private func makeTempDir() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("amber-continuous-work-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    func testZeroTasksProducesEmptyProjection() async throws {
        let dir = try makeTempDir()
        let (workspace, _, _, _) = try await makeIsolatedWorkspace(tempDir: dir)
        XCTAssertTrue(workspace.continuousWorkItems().isEmpty)
    }

    func testMultiTaskAggregationDeduplicatesAndAvoidsFabricatedPercentages() async throws {
        let dir = try makeTempDir()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let source = StubWatchSource()
        let binding = DesktopWatchBinding(
            requirement: "盯住发布流水线并复验核心回归",
            hubID: "codex:hub-1",
            workItemID: "work:release-1",
            threadIDs: ["codex:worker-a", "codex:worker-b"],
            targetVersion: "v2.4.0",
            regression: "工作条渲染与跨端同步",
            observationSeconds: 60
        )
        source.value = DesktopWatchReceipt(
            workItemID: binding.workItemID,
            ownerDeviceID: "mac-local-test",
            revision: 3,
            hub: .running,
            threads: ["codex:worker-a": .finished, "codex:worker-b": .running]
        )
        let (workspace, watches, _, origin) = try await makeIsolatedWorkspace(
            tempDir: dir,
            watchSource: source,
            clock: { now }
        )

        let watch = try await watches.start(binding, origin: origin)

        // Independent background task with unknown total steps (must NOT fabricate percentage or step ratio)
        let bgID = try await workspace.agentTasks.begin(
            conversationID: UUID(),
            title: "整理季度日志与错误聚类",
            source: .background,
            independentPolicy: true,
            cancel: {}
        )
        let bgWork = DesktopBackgroundWork(
            origin: origin,
            request: "整理季度日志并输出异常摘要",
            deadline: now.addingTimeInterval(1800),
            maxRounds: 20,
            tools: true,
            checkpoint: "已完成 3 份核心日志拉取，正在聚类超时错误"
        )
        let savedBg = try await workspace.agentTasks.journal.change(bgID) {
            $0.background = bgWork
            $0.transactions = [
                DesktopToolTransaction(id: "t1", name: "workspace_file_read", argsDigest: "a", effect: "pure", state: "finished", outcome: "completed"),
                DesktopToolTransaction(id: "t2", name: "terminal_exec", argsDigest: "b", effect: "sideEffect", state: "started")
            ]
        }
        workspace.agentTasks.publish(savedBg)

        // Background task with explicit recipeSteps (total IS known)
        let recipeID = try await workspace.agentTasks.begin(
            conversationID: UUID(),
            title: "执行预设数据核对流程",
            source: .recipe,
            independentPolicy: true,
            cancel: {}
        )
        let savedRecipe = try await workspace.agentTasks.journal.change(recipeID) {
            $0.background = DesktopBackgroundWork(
                origin: origin,
                request: "执行预设核对",
                deadline: now.addingTimeInterval(1800),
                maxRounds: 10,
                tools: true
            )
            $0.recipeSteps = [
                DesktopTaskStep(stepId: "r1", title: "拉取指标", status: "done"),
                DesktopTaskStep(stepId: "r2", title: "对比基线", status: "running"),
                DesktopTaskStep(stepId: "r3", title: "汇总结论", status: "pending")
            ]
        }
        workspace.agentTasks.publish(savedRecipe)

        // Active collaboration run (merged into continuousWorkItems so DesktopCollaborationProgress is never duplicated)
        let collab = DesktopCollaborationRun(
            id: UUID(),
            parentConversationID: origin,
            objective: "对比三种离线缓存失效策略",
            isCouncil: true,
            createdAt: now.addingTimeInterval(-95),
            outputs: [
                DesktopCollaborationOutput(id: UUID(), name: "架构席", modelName: "Neon", status: .completed),
                DesktopCollaborationOutput(id: UUID(), name: "性能席", modelName: "Astra", status: .running)
            ],
            status: .running
        )
        workspace.composerRunID = collab.id

        let projected = DesktopContinuousWorkProjector.project(
            watches: watches.watches,
            inspectorRuns: workspace.inspectorRuns,
            agentRecords: workspace.agentTasks.records,
            collaborations: [collab],
            decisions: workspace.workDecisions,
            localDeviceName: "MacBook Pro"
        )

        // Watch + bg + recipe + collab = 4 distinct items (watch's journal entry must NOT appear twice!)
        XCTAssertEqual(projected.count, 4)
        XCTAssertEqual(projected.filter { $0.taskID == watch.id }.count, 1)

        let bgItem = try XCTUnwrap(projected.first { $0.taskID == bgID })
        XCTAssertNil(bgItem.progressLabel, "Unknown total steps must not fabricate a ratio or percentage")
        XCTAssertFalse(bgItem.stage.contains("%"))
        XCTAssertTrue(bgItem.latestProgress.contains("聚类超时错误"))
        XCTAssertEqual(bgItem.executionDevice, "MacBook Pro")

        let recipeItem = try XCTUnwrap(projected.first { $0.taskID == recipeID })
        XCTAssertEqual(recipeItem.progressLabel, "1/3 步")

        let watchItem = try XCTUnwrap(projected.first { $0.taskID == watch.id })
        XCTAssertEqual(watchItem.progressLabel, "1/2 子线程")
        XCTAssertTrue(watchItem.capabilities.stopsWatchOnly)
        XCTAssertEqual(watchItem.capabilities.stopActionTitle, "停止盯守")

        let collabItem = try XCTUnwrap(projected.first { $0.collaborationRunID == collab.id })
        XCTAssertEqual(collabItem.progressLabel, "1/2 席")
        XCTAssertFalse(collabItem.capabilities.stopsWatchOnly)
        XCTAssertEqual(collabItem.capabilities.stopActionTitle, "取消原任务")
    }

    func testStopSemanticsExplicitlyDistinguishStopWatchFromCancelOriginalTask() async throws {
        let dir = try makeTempDir()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let source = StubWatchSource()
        let binding = DesktopWatchBinding(
            requirement: "盯守夜间基准测试",
            hubID: "codex:hub-stop",
            workItemID: "work:stop-1",
            threadIDs: ["codex:w1"],
            targetVersion: "v1.0.1",
            regression: "基准耗时",
            observationSeconds: 30
        )
        source.value = DesktopWatchReceipt(
            workItemID: binding.workItemID,
            ownerDeviceID: "mac-local-test",
            revision: 1,
            hub: .running,
            threads: ["codex:w1": .running]
        )
        let (workspace, watches, _, origin) = try await makeIsolatedWorkspace(tempDir: dir, watchSource: source, clock: { now })
        let watch = try await watches.start(binding, origin: origin)

        var bgCancelled = false
        let bgID = try await workspace.agentTasks.begin(
            conversationID: UUID(),
            title: "本机日志压缩任务",
            source: .background,
            independentPolicy: true,
            cancel: { bgCancelled = true }
        )
        let bgRecord = try await workspace.agentTasks.journal.change(bgID) {
            $0.background = DesktopBackgroundWork(
                origin: origin,
                request: "压缩归档日志",
                deadline: now.addingTimeInterval(600),
                maxRounds: 10,
                tools: true
            )
        }
        workspace.agentTasks.publish(bgRecord)
        workspace.backgroundGenerations[bgID] = DesktopGeneration()

        let items = workspace.continuousWorkItems()
        let watchItem = try XCTUnwrap(items.first { $0.taskID == watch.id })
        let bgItem = try XCTUnwrap(items.first { $0.taskID == bgID })

        XCTAssertTrue(watchItem.capabilities.stopsWatchOnly)
        XCTAssertEqual(watchItem.capabilities.stopActionTitle, "停止盯守")
        XCTAssertFalse(bgItem.capabilities.stopsWatchOnly)
        XCTAssertEqual(bgItem.capabilities.stopActionTitle, "取消原任务")

        // Supplement & Pause/Resume watch
        try await workspace.supplementWorkItem(watchItem, text: "重点看冷启动数据")
        XCTAssertEqual(watches.watches.first(where: { $0.id == watch.id })?.supplement, "重点看冷启动数据")
        try await workspace.togglePauseWorkItem(watchItem)
        XCTAssertEqual(watches.watches.first(where: { $0.id == watch.id })?.paused, true)

        // Stop watch -> stops ONLY local watch, preserves original task (never enqueues remote cancel)
        let pausedWatchItem = try XCTUnwrap(workspace.continuousWorkItems().first { $0.taskID == watch.id })
        try await workspace.stopWorkItem(pausedWatchItem)
        let stoppedWatch = try XCTUnwrap(watches.watches.first { $0.id == watch.id })
        XCTAssertEqual(stoppedWatch.phase, .stopped)
        XCTAssertEqual(stoppedWatch.detail, "原任务未取消")
        XCTAssertTrue(source.enqueued.isEmpty)

        // Stop background task -> cancels the actual underlying background task
        try await workspace.stopWorkItem(bgItem)
        XCTAssertTrue(bgCancelled)
        XCTAssertTrue(workspace.agentTasks.isCancelled(bgID))
    }

    func testDecisionReminderDeferPartialContinueAnswerAndDeduplication() async throws {
        let dir = try makeTempDir()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let (workspace, _, _, origin) = try await makeIsolatedWorkspace(tempDir: dir, clock: { now })

        let bgID = try await workspace.agentTasks.begin(
            conversationID: UUID(),
            title: "迁移多端图标资源与回归脚本",
            source: .background,
            independentPolicy: true,
            cancel: {}
        )
        let bgRecord = try await workspace.agentTasks.journal.change(bgID) {
            $0.background = DesktopBackgroundWork(
                origin: origin,
                request: "迁移图标并校验脚本",
                deadline: now.addingTimeInterval(1200),
                maxRounds: 15,
                tools: true
            )
        }
        workspace.agentTasks.publish(bgRecord)

        // Raise a structured decision reminder with recommendation, rationale, affectedPart, continuingPart
        let outcome1 = workspace.workDecisions.raise(
            taskID: bgID,
            workItemID: "work:icons-1",
            explicitKey: "icon-export-format",
            question: "导出高分屏图标时采用哪种格式？",
            options: ["保留 SVG + 2x PNG", "仅导出 PDF 矢量"],
            recommendation: "保留 SVG + 2x PNG",
            rationale: "兼容现有跨端构建脚本，且不会增加运行时栅格化开销",
            affectedPart: "图标导出分支",
            continuingPart: "其余 4 项脚本校验与清单比对继续执行"
        )
        guard case .created(let reminder) = outcome1 else {
            return XCTFail("Expected newly created decision reminder")
        }

        // Duplicate raise while active must NOT create a second reminder
        let duplicateWhileActive = workspace.workDecisions.raise(
            taskID: bgID,
            workItemID: "work:icons-1",
            explicitKey: "icon-export-format",
            question: "导出高分屏图标时采用哪种格式？",
            options: ["保留 SVG + 2x PNG", "仅导出 PDF 矢量"]
        )
        guard case .alreadyActive(let sameReminder) = duplicateWhileActive else {
            return XCTFail("Duplicate active question must not re-remind")
        }
        XCTAssertEqual(sameReminder.id, reminder.id)
        XCTAssertEqual(workspace.workDecisions.reminders.count, 1)

        // Underlying background task is NOT globally paused while decision waits, and blockedReason does NOT duplicate decision content
        let projectedPending = try XCTUnwrap(workspace.continuousWorkItems().first { $0.taskID == bgID })
        XCTAssertTrue(projectedPending.isWaitingDecision)
        XCTAssertFalse(projectedPending.isPaused)
        XCTAssertNil(projectedPending.blockedReason, "Blocked reason must not duplicate the pending decision content")
        XCTAssertTrue(projectedPending.isLocalDevice)
        XCTAssertEqual(projectedPending.pausedPartNote, "图标导出分支")
        XCTAssertEqual(projectedPending.continuingPartNote, "其余 4 项脚本校验与清单比对继续执行")
        XCTAssertNil(projectedPending.formalApprovalTask, "Decision reminder must remain distinct from formal approval")

        // Defer (稍后再答): clears active pending state without pausing the task
        workspace.deferWorkDecision(reminder)
        let projectedDeferred = try XCTUnwrap(workspace.continuousWorkItems().first { $0.taskID == bgID })
        XCTAssertFalse(projectedDeferred.isWaitingDecision)
        XCTAssertTrue(projectedDeferred.hasDeferredDecision)
        XCTAssertFalse(projectedDeferred.isPaused)

        // Reopen and answer -> persists dedup entry AND delivers targeted supplement to original task
        workspace.reopenWorkDecision(reminder)
        await workspace.answerWorkDecision(reminder, answer: "保留 SVG + 2x PNG")

        let updatedRecord = try await workspace.agentTasks.journal.value(bgID)
        XCTAssertTrue(updatedRecord.background?.notes.contains { $0.text.contains("保留 SVG + 2x PNG") } == true)
        XCTAssertTrue(workspace.workDecisions.reminders.isEmpty)

        // Same question raised again returns alreadyAnswered (never reminds twice), even after store reload!
        let reloadedStore = DesktopWorkDecisionStore(directory: dir.appendingPathComponent("schedules"), clock: { now })
        let reRaised = reloadedStore.raise(
            taskID: bgID,
            workItemID: "work:icons-1",
            explicitKey: "icon-export-format",
            question: "导出高分屏图标时采用哪种格式？"
        )
        guard case .alreadyAnswered(let cached) = reRaised else {
            return XCTFail("Answered decision must be deduplicated after reload")
        }
        XCTAssertEqual(cached.answer, "保留 SVG + 2x PNG")
    }

    func testAskUserQuestionParsingIsBackwardCompatibleAndSupportsStructuredDecisionFields() throws {
        let legacy = try XCTUnwrap(DesktopToolApproval.Question.parse(#"{"question":"继续吗？","options":["继续","取消"]}"#))
        XCTAssertEqual(legacy.question, "继续吗？")
        XCTAssertEqual(legacy.options, ["继续", "取消"])
        XCTAssertNil(legacy.recommendation)
        XCTAssertNil(legacy.rationale)

        let rich = try XCTUnwrap(DesktopToolApproval.Question.parse(#"""
        {
          "question": "是否合并数据库索引迁移？",
          "options": ["分两步灰度迁移", "一次性重建"],
          "recommendation": "分两步灰度迁移",
          "rationale": "避免大表锁表影响在线查询",
          "decision_key": "db-index-migration-v2",
          "affected_part": "索引变更脚本",
          "continuing_part": "其余单元测试与文档整理继续运行"
        }
        """#))
        XCTAssertEqual(rich.recommendation, "分两步灰度迁移")
        XCTAssertEqual(rich.rationale, "避免大表锁表影响在线查询")
        XCTAssertEqual(rich.decisionKey, "db-index-migration-v2")
        XCTAssertEqual(rich.affectedPart, "索引变更脚本")
        XCTAssertEqual(rich.continuingPart, "其余单元测试与文档整理继续运行")
    }

    func testCrossDeviceVisibilityRemoteSupplementAndAnsweredDecisionDeduplication() async throws {
        let dir = try makeTempDir()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let source = StubWatchSource()
        let binding = DesktopWatchBinding(
            requirement: "跨端核验发布包并盯守日志",
            hubID: "codex:hub-xdev",
            workItemID: "work:xdev-42",
            threadIDs: ["codex:child-1"],
            targetVersion: "v3.1.0",
            regression: "登录态恢复",
            observationSeconds: 45
        )
        source.value = DesktopWatchReceipt(
            workItemID: binding.workItemID,
            ownerDeviceID: "mac-local-test",
            revision: 2,
            hub: .running,
            threads: ["codex:child-1": .running]
        )
        let (workspace, watches, scheduler, origin) = try await makeIsolatedWorkspace(tempDir: dir, watchSource: source, clock: { now })
        let watch = try await watches.start(binding, origin: origin)

        // Create a background task that asks a decision via ask_user (and a formal L3 approval task separately)
        let bgID = try await workspace.agentTasks.begin(
            conversationID: UUID(),
            title: "跨端构建检查",
            source: .background,
            independentPolicy: true,
            cancel: {}
        )
        let bgRec = try await workspace.agentTasks.journal.change(bgID) {
            $0.background = DesktopBackgroundWork(
                origin: origin,
                request: "检查跨端包体",
                deadline: now.addingTimeInterval(900),
                maxRounds: 10,
                tools: true
            )
        }
        workspace.agentTasks.publish(bgRec)
        let askArgs = #"{"question":"是否保留调试符号表？","options":["保留 dSYM","裁剪以缩小体积"],"recommendation":"保留 dSYM","rationale":"方便崩溃回溯","decision_key":"keep-dsym-v3"}"#
        try await workspace.agentTasks.requestApproval(
            runID: bgID,
            approval: DesktopToolApproval(id: "ask-1", name: "ask_user", arguments: askArgs, reason: "是否保留调试符号表？")
        )

        // 1. Visibility from another device via existing DesktopBoard + DesktopCloudMacBridge tasks-snapshot
        let bridge = DesktopCloudMacBridge(
            tasks: workspace.agentTasks,
            scheduler: scheduler,
            boardProvider: { workspace.boardItems(now: now) },
            deviceIdProvider: { "mac-local-test" }
        )
        let snapshot = bridge.buildTasksSnapshotRequest(nowMs: Int64(now.timeIntervalSince1970 * 1000))
        XCTAssertTrue(snapshot.runs.contains { $0.id == "watch:\(watch.id.uuidString)" && $0.executionHost == "mac" })
        let bgSnap = try XCTUnwrap(snapshot.runs.first { $0.id == "bg:\(bgID.uuidString)" })
        XCTAssertEqual(bgSnap.column, AmberControl.BoardItem.Column.needsYou.rawValue)
        XCTAssertTrue(bgSnap.waitingForReply)
        XCTAssertTrue(bgSnap.detail.contains("是否保留调试符号表"))

        // 2. Remote device supplements an original dialogue work item (reusing existing DesktopMacDialogueCoordinator)
        let coordinator = DesktopMacDialogueCoordinator(
            fileURL: dir.appendingPathComponent("mac-dialogue-state.json")
        )
        workspace.attachMacDialogue(coordinator)
        let (_, createdReceipt) = try coordinator.submit(
            deviceId: "iphone-peer-1",
            requestId: "req-start-1",
            text: "分析构建产物大小",
            kind: "message",
            conversationId: "conv-remote-1"
        )
        let workItemId = try XCTUnwrap(createdReceipt.workItemIds.first)
        XCTAssertTrue(coordinator.markRunStarted(workItemId: workItemId, statusText: "Mac 端正在处理…"))
        let (_, followupReceipt) = try coordinator.submit(
            deviceId: "iphone-peer-1",
            requestId: "req-followup-1",
            text: "顺便输出各个 Framework 的体积占比",
            kind: "followup",
            workItemId: workItemId,
            conversationId: "conv-remote-1"
        )
        XCTAssertEqual(followupReceipt.workItemIds, [workItemId])
        XCTAssertEqual(coordinator.pendingFollowups(workItemId: workItemId).last?.text, "顺便输出各个 Framework 的体积占比")

        // 3. Another device answers the decision via DesktopCloudMacBridge.consumeResolution -> deduplicated on Mac!
        let canonicalID = DesktopCloudMacBridge.canonicalApprovalId(runID: bgID, toolCallId: "ask-1")
        let remoteResolution = DesktopSSEApprovalResolvedPayload(
            runId: bgID.uuidString.lowercased(),
            ownerDeviceId: "mac-local-test",
            trustedForeground: true,
            biometricVerified: false,
            id: canonicalID,
            status: "answered",
            actorDeviceId: "iphone-peer-1",
            toolCallId: "ask-1",
            answer: "保留 dSYM",
            statusOnly: false
        )
        let applied = await bridge.consumeResolution(remoteResolution)
        XCTAssertEqual(applied, DesktopApprovalDecisionResult.applied)

        // Verify Mac decision store & ask_user lookup now reuse the remote answer and never re-prompt!
        let reused = workspace.agentTasks.answeredDecisionLookup?(bgID, "keep-dsym-v3", "是否保留调试符号表？")
        XCTAssertEqual(reused, "保留 dSYM")
        let dedupOutcome = workspace.workDecisions.raise(
            taskID: bgID,
            explicitKey: "keep-dsym-v3",
            question: "是否保留调试符号表？"
        )
        guard case .alreadyAnswered(let answered) = dedupOutcome else {
            return XCTFail("Decision answered on another device must not prompt again on Mac")
        }
        XCTAssertEqual(answered.answer, "保留 dSYM")
        XCTAssertEqual(answered.answeredByDeviceID, "iphone-peer-1")

        // 4. Formal high-risk approval remains strictly separate from decision reminders (never replaced)
        let formalID = try await workspace.agentTasks.begin(
            conversationID: UUID(),
            title: "清理旧产物脚本",
            source: .background,
            independentPolicy: true,
            cancel: {}
        )
        let formalRec = try await workspace.agentTasks.journal.change(formalID) {
            $0.background = DesktopBackgroundWork(origin: origin, request: "清理构建目录", deadline: now.addingTimeInterval(600), maxRounds: 5, tools: true)
        }
        workspace.agentTasks.publish(formalRec)
        try await workspace.agentTasks.requestApproval(
            runID: formalID,
            approval: DesktopToolApproval(id: "term-1", name: "terminal_exec", arguments: #"{"command":"rm -rf build/tmp"}"#, reason: "运行终端清理临时构建目录")
        )
        let formalItem = try XCTUnwrap(workspace.continuousWorkItems().first { $0.taskID == formalID })
        XCTAssertTrue(formalItem.isWaitingApproval)
        XCTAssertNotNil(formalItem.formalApprovalTask)
        XCTAssertNil(formalItem.decision, "Formal tool approval must use DesktopToolApprovalCard, not a decision reminder")
    }
}

#if !AMBER_MAC_PREVIEW
@MainActor
final class DesktopContinuousWorkSnapshotTests: XCTestCase {
    private final class PreviewStubProvider: DesktopTextProvider {
        func start(
            configuration: DesktopProviderConfiguration,
            apiKey: String,
            messages: [DesktopMessage],
            responseID: UUID
        ) throws -> DesktopGeneration {
            DesktopGeneration()
        }
    }

    @MainActor
    private final class PreviewWatchSource: DesktopWatchSource {
        var receipts: [String: DesktopWatchReceipt] = [:]
        func receipt(for job: DesktopWatchBinding) -> DesktopWatchReceipt? { receipts[job.workItemID] }
        func enqueue(_ request: DesktopWatchReceipt.Request, for watch: DesktopTaskWatch) {}
    }

    private func renderToPNG<V: View>(
        _ view: V,
        size: CGSize,
        outputURL: URL
    ) async throws {
        let controller = NSHostingController(
            rootView: view
                .frame(width: size.width, height: size.height)
                .environment(\.colorScheme, .light)
        )
        let window = NSWindow(contentViewController: controller)
        window.appearance = NSAppearance(named: .aqua)
        window.setContentSize(size)
        window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
        window.orderFront(nil)
        defer { window.orderOut(nil) }

        controller.view.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(160))
        controller.view.layoutSubtreeIfNeeded()

        let targetView = controller.view
        guard let bitmap = targetView.bitmapImageRepForCachingDisplay(in: targetView.bounds) else {
            throw DesktopRuntimeError.message("无法生成截图位图")
        }
        targetView.cacheDisplay(in: targetView.bounds, to: bitmap)
        guard let data = bitmap.representation(using: .png, properties: [:]) else {
            throw DesktopRuntimeError.message("无法编码 PNG")
        }
        try FileManager.default.createDirectory(at: outputURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: outputURL, options: .atomic)
        XCTAssertTrue(FileManager.default.fileExists(atPath: outputURL.path))
        XCTAssertGreaterThan(data.count, 2_000)
    }

    func testCaptureWorkBarAndInspectorScreenshots() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("amber-workbar-snap-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // AmberMacTests
            .deletingLastPathComponent() // macApp
        let outDir = repoRoot.appendingPathComponent("build/work-bar", isDirectory: true)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

        let suiteName = "amber.snap.workbar.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        let settings = DesktopSettings(defaults: defaults, credentials: DesktopMemoryCredentials())
        let now = Date()

        let mainConv = DesktopConversation(
            title: "持续工作与决策验证",
            messages: [
                DesktopMessage(role: .user, text: "帮我后台推进多端构建回归并持续盯住 Synara 流水线，有重大取舍时再提醒我拍板。"),
                DesktopMessage(role: .assistant, text: "好的，我已经把构建回归与流水线盯守放到持续工作里推进，主聊随时可以继续讨论其他事情。")
            ]
        )
        let delegatedRecord = DesktopConversation(
            title: "手机委派 · 检查 iOS 包体与资源清单",
            messages: [
                DesktopMessage(role: .user, text: "帮我看下最新构建的包体变化"),
                DesktopMessage(role: .assistant, text: "已完成分析，增量主要来自语音模型资源。")
            ]
        )
        let tasks = DesktopAgentTasks(directory: tempDir.appendingPathComponent("journal"), defaults: defaults)
        tasks.toolsEnabled = true
        let decisions = DesktopWorkDecisionStore(directory: tempDir.appendingPathComponent("schedules"))
        let workspace = DesktopWorkspace(
            settings: settings,
            storage: DesktopMemoryConversationStorage([mainConv, delegatedRecord]),
            provider: PreviewStubProvider(),
            initialConversations: [mainConv, delegatedRecord],
            files: DesktopWorkspaceFiles(
                directory: tempDir.appendingPathComponent("workspaces"),
                locationsFile: tempDir.appendingPathComponent("locations.json")
            ),
            agentTasks: tasks,
            workDecisions: decisions
        )
        await workspace.waitUntilLoaded()
        await tasks.waitUntilLoaded()
        workspace.select(mainConv.id)
        workspace.primaryConversationID = mainConv.id
        workspace.dialogueRunConversationIDs.insert(delegatedRecord.id)
        workspace.externalLetters = [
            DesktopExternalLetter(
                id: "letter-synth-1",
                sender: "CI 巡检脚本",
                senderID: "local:ci",
                text: "昨晚增量包构建已完成，等待主线合并后触发归档。",
                reply: "已记录，等待主线确认。",
                pending: false,
                date: now.addingTimeInterval(-1800),
                isRead: true
            )
        ]

        let scheduler = DesktopScheduler(
            store: DesktopScheduleStore(directory: tempDir.appendingPathComponent("schedules")),
            defaults: defaults,
            runner: { _, slot in DesktopScheduleRunRecord(scheduledFor: slot, startedAt: now, status: .completed) },
            timerEnabled: false
        )
        await scheduler.waitUntilLoaded()
        workspace.scheduler = scheduler

        let source = PreviewWatchSource()
        let watchBinding = DesktopWatchBinding(
            requirement: "盯守 Synara 双审与发布分支构建",
            hubID: "codex:hub-demo",
            workItemID: "work:synara-release-demo",
            threadIDs: ["codex:pass1-astra", "codex:pass2-neon"],
            targetVersion: "2.6.0-rc1",
            regression: "工作条渲染 + 决策去重",
            observationSeconds: 120
        )
        source.receipts[watchBinding.workItemID] = DesktopWatchReceipt(
            workItemID: watchBinding.workItemID,
            ownerDeviceID: "mac-snap",
            revision: 5,
            hub: .running,
            threads: ["codex:pass1-astra": .finished, "codex:pass2-neon": .running]
        )
        let watches = DesktopTaskWatches(
            directory: tempDir.appendingPathComponent("schedules"),
            deviceID: "mac-snap",
            tasks: tasks,
            source: source,
            clock: { now.addingTimeInterval(-312) }
        )
        workspace.attachTaskWatches(watches)
        let watch = try await watches.start(watchBinding, origin: mainConv.id)

        // Task 2: Independent background run (running, no fabricated percentage)
        let bgID = try await tasks.begin(
            conversationID: UUID(),
            title: "梳理三端日志与跨端状态同步",
            source: .background,
            independentPolicy: true,
            cancel: {}
        )
        let bgRecord = try await tasks.journal.change(bgID) {
            $0.createdAt = now.addingTimeInterval(-195)
            $0.background = DesktopBackgroundWork(
                origin: mainConv.id,
                request: "对比三端日志并汇总跨端状态差异",
                deadline: now.addingTimeInterval(3600),
                maxRounds: 24,
                tools: true,
                checkpoint: "已完成 macOS 与 Android 日志采样，正在比对审批回执字段"
            )
            $0.transactions = [
                DesktopToolTransaction(id: "tx-1", name: "workspace_file_read", argsDigest: "1", effect: "pure", state: "finished", outcome: "completed"),
                DesktopToolTransaction(id: "tx-2", name: "search_web", argsDigest: "2", effect: "networkRead", state: "started")
            ]
        }
        tasks.publish(bgRecord)

        // Task 3: Recipe background task with known total steps
        let recipeID = try await tasks.begin(
            conversationID: UUID(),
            title: "核对内置手册与多端差异清单",
            source: .recipe,
            independentPolicy: true,
            cancel: {}
        )
        let recipeRecord = try await tasks.journal.change(recipeID) {
            $0.createdAt = now.addingTimeInterval(-78)
            $0.background = DesktopBackgroundWork(
                origin: mainConv.id,
                request: "核对内置手册章节并检查字段一致性",
                deadline: now.addingTimeInterval(1800),
                maxRounds: 12,
                tools: true
            )
            $0.recipeSteps = [
                DesktopTaskStep(stepId: "s1", title: "读取 04 主动与任务章节", status: "done"),
                DesktopTaskStep(stepId: "s2", title: "核对多端默认阈值与差异", status: "running"),
                DesktopTaskStep(stepId: "s3", title: "生成差异摘要", status: "pending")
            ]
        }
        tasks.publish(recipeRecord)

        // Task 4: Fourth running background task (so expanded view clearly demonstrates ~3-row cap + internal scroll)
        let extraID = try await tasks.begin(
            conversationID: UUID(),
            title: "校验语音通话断网重连日志",
            source: .background,
            independentPolicy: true,
            cancel: {}
        )
        let extraRecord = try await tasks.journal.change(extraID) {
            $0.createdAt = now.addingTimeInterval(-42)
            $0.background = DesktopBackgroundWork(
                origin: mainConv.id,
                request: "排查语音重连日志",
                deadline: now.addingTimeInterval(1800),
                maxRounds: 10,
                tools: true,
                checkpoint: "已抽取近 3 次重连片段，正在比对状态机迁移"
            )
        }
        tasks.publish(extraRecord)

        // Screenshot 3: 默认细条（单行无按钮：状态点、任务名、一句最新进展、用时、+3；本机设备不展示）
        try await renderToPNG(
            VStack(spacing: 0) {
                Spacer(minLength: 18)
                DesktopComposer(workspace: workspace, workBarInitialCollapsed: true)
            }
            .background(DesktopTheme.paper),
            size: CGSize(width: 820, height: 196),
            outputURL: outDir.appendingPathComponent("03-collapsed-capsule.png")
        )

        // Screenshot 1: 多任务展开（点细条展开：每任务一行 名称 · 进展 · 用时 + 「…」菜单，最多约 3 行高超出滚动）
        try await renderToPNG(
            VStack(spacing: 0) {
                Spacer(minLength: 16)
                DesktopComposer(workspace: workspace, workBarInitialCollapsed: false)
            }
            .background(DesktopTheme.paper),
            size: CGSize(width: 820, height: 296),
            outputURL: outDir.appendingPathComponent("01-running-multi-expanded.png")
        )

        // Screenshot 4: 和语音条共存（默认一行细条在真实语音通话条上方共存，简洁克制无按钮）
        workspace.voiceCall.phase = .listening
        workspace.voiceCall.callStartedAt = now.addingTimeInterval(-142)
        workspace.voiceCall.liveAgentCaption = "我在听，后台几项任务还在稳步推进。"
        try await renderToPNG(
            VStack(spacing: 0) {
                Spacer(minLength: 16)
                DesktopComposer(workspace: workspace, workBarInitialCollapsed: true)
            }
            .background(alignment: .bottom) {
                DesktopVoiceCallBottomGlow(phase: workspace.voiceCall.phase, isMuted: false)
            }
            .background(DesktopTheme.paper),
            size: CGSize(width: 820, height: 245),
            outputURL: outDir.appendingPathComponent("04-coexist-voice-call.png")
        )
        workspace.voiceCall.phase = .idle
        workspace.voiceCall.callStartedAt = nil

        // Add structured decision reminder (non-blocking partial pause: dependent part waits, rest continues)
        let decisionOutcome = workspace.workDecisions.raise(
            taskID: bgID,
            workItemID: "work:sync-schema-1",
            explicitKey: "sync-conflict-strategy",
            question: "跨端任务快照字段冲突时，采用哪种合并策略？",
            options: ["以最新修订号优先", "保留双方变更待合并"],
            recommendation: "以最新修订号优先",
            rationale: "状态类字段天然幂等，按修订号收敛可避免多端互相覆盖。",
            affectedPart: "跨端快照合并写入",
            continuingPart: "其余日志采样与手册核对继续推进"
        )
        guard case .created = decisionOutcome else {
            return XCTFail("Expected decision reminder for screenshot")
        }

        // Screenshot 2: 需要拍板（上方展示默认一行拍板细条，下方展示点「其他…」后的展开态 + 输入框）
        try await renderToPNG(
            VStack(spacing: 14) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("默认拍板细条")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(DesktopTheme.inkTertiary)
                        .padding(.horizontal, 4)
                    DesktopWorkBar(workspace: workspace, initialCollapsed: true)
                }
                .frame(maxWidth: DesktopTheme.contentWidth)
                .padding(.horizontal, 24)
                .frame(maxWidth: .infinity)

                Divider()
                    .frame(maxWidth: DesktopTheme.contentWidth)
                    .padding(.horizontal, 24)

                VStack(alignment: .leading, spacing: 2) {
                    Text("点「其他…」展开完整选项")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(DesktopTheme.inkTertiary)
                        .frame(maxWidth: DesktopTheme.contentWidth, alignment: .leading)
                        .padding(.horizontal, 28)
                        .frame(maxWidth: .infinity)
                    DesktopComposer(workspace: workspace, workBarInitialCollapsed: false)
                }
            }
            .padding(.top, 18)
            .background(DesktopTheme.paper),
            size: CGSize(width: 820, height: 500),
            outputURL: outDir.appendingPathComponent("02-waiting-decision.png")
        )

        // Screenshot 5: 右栏详情面板（精简每任务一块，操作收进「…」菜单，位于「委派与来信」上方）
        await tasks.finish(extraID, status: .completed)
        await tasks.finish(recipeID, status: .completed)
        try await renderToPNG(
            DesktopInspector(
                workspace: workspace,
                onLocate: { _ in },
                onOpenFiles: {},
                onOpenTasks: {},
                initialTab: .activity
            )
            .background(DesktopTheme.paper),
            size: CGSize(width: 344, height: 860),
            outputURL: outDir.appendingPathComponent("05-inspector-detail-panel.png")
        )

        // Verify all 5 files exist
        for name in [
            "01-running-multi-expanded.png",
            "02-waiting-decision.png",
            "03-collapsed-capsule.png",
            "04-coexist-voice-call.png",
            "05-inspector-detail-panel.png"
        ] {
            let path = outDir.appendingPathComponent(name).path
            XCTAssertTrue(FileManager.default.fileExists(atPath: path), "Missing screenshot: \(name)")
        }
        _ = watch
    }
}
#endif
