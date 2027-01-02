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
        let delivery = try await workspace.answerWorkDecision(reminder, answer: "保留 SVG + 2x PNG")
        XCTAssertEqual(delivery, .delivered)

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

        // Create a cross-device background task that asks a decision via ask_user (and a formal L3 approval task separately)
        let bgID = try await workspace.agentTasks.begin(
            conversationID: UUID(),
            title: "跨端构建检查",
            route: .roundtrip("rt-xdev-42"),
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

@MainActor
final class DesktopWorkBarPass1FixTests: XCTestCase {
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
        func receipt(for job: DesktopWatchBinding) -> DesktopWatchReceipt? { value }
        func enqueue(_ request: DesktopWatchReceipt.Request, for watch: DesktopTaskWatch) {}
    }

    private final class CaptureReportingTransport: DesktopCloudMacReportingTransport, @unchecked Sendable {
        let lock = NSLock()
        var uploadedApprovals: [DesktopMacApprovalReportRequest] = []
        var uploadedSnapshots: [DesktopMacTasksSnapshotRequest] = []

        func reportProgress(_ progress: DesktopTaskProgress, route: DesktopTaskRoute) async throws {}
        func fetchDecision(id: String) async throws -> DesktopSSEApprovalResolvedPayload {
            DesktopSSEApprovalResolvedPayload(id: id, status: "pending")
        }
        func reportDeviceApproval(_ request: DesktopMacApprovalReportRequest) async throws -> DesktopMacApprovalReportResponse {
            lock.withLock { uploadedApprovals.append(request) }
            return DesktopMacApprovalReportResponse(id: request.id, status: "pending")
        }
        func resolveApproval(id: String, request: DesktopApprovalResolveRequest, trustedForeground: Bool, biometricVerified: Bool) async throws -> DesktopApprovalResolveResponse {
            DesktopApprovalResolveResponse(resolved: true, id: id, status: "approved")
        }
        func putDeviceTasksSnapshot(_ request: DesktopMacTasksSnapshotRequest) async throws -> DesktopMacTasksSnapshotResponse {
            lock.withLock { uploadedSnapshots.append(request) }
            return DesktopMacTasksSnapshotResponse(accepted: true)
        }
        func postExternalSessions(_ request: DesktopMacExternalSessionsRequest) async throws -> DesktopMacExternalSessionsResponse {
            DesktopMacExternalSessionsResponse(accepted: true, count: request.sessions.count)
        }
    }

    private func makeTempDir() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("amber-pass1-fix-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func makeFixture(
        tempDir: URL,
        watchSource: StubWatchSource = StubWatchSource(),
        clock: @escaping () -> Date = Date.init
    ) async throws -> (
        workspace: DesktopWorkspace,
        watches: DesktopTaskWatches,
        scheduler: DesktopScheduler,
        origin: UUID
    ) {
        let suiteName = "amber.test.pass1.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        let settings = DesktopSettings(defaults: defaults, credentials: DesktopMemoryCredentials())
        let mainConv = DesktopConversation(
            title: "主聊",
            messages: [DesktopMessage(role: .user, text: "帮我处理后台任务")]
        )
        let tasks = DesktopAgentTasks(directory: tempDir.appendingPathComponent("journal"), defaults: defaults)
        tasks.toolsEnabled = true
        let decisions = DesktopWorkDecisionStore(directory: tempDir.appendingPathComponent("schedules"), clock: clock)
        let workspace = DesktopWorkspace(
            settings: settings,
            storage: DesktopMemoryConversationStorage([mainConv]),
            provider: StubTextProvider(),
            initialConversations: [mainConv],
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
        return (workspace, watches, scheduler, mainConv.id)
    }

    // P1-01: 决策工具禁止读写不属于当前会话的任务，且多任务缺省 taskID 时报错
    func testP1_01_DecisionToolRejectsCrossConversationTaskAndAmbiguousTarget() async throws {
        let dir = try makeTempDir()
        let (workspace, _, _, origin) = try await makeFixture(tempDir: dir)
        let foreignConv = UUID()
        let foreignTaskID = try await workspace.agentTasks.begin(
            conversationID: foreignConv,
            title: "其他会话秘密任务",
            source: .background,
            independentPolicy: true,
            cancel: {}
        )
        let foreignKey = DesktopWorkDecisionStore.canonicalKey(
            taskID: foreignTaskID,
            explicitKey: "secret-key",
            question: "是否导出机密报告？"
        )
        _ = workspace.workDecisions.recordAnswer(
            decisionKey: foreignKey,
            answer: "机密答案-XYZ",
            deviceID: "other-device-secret",
            taskID: foreignTaskID,
            question: "是否导出机密报告？"
        )

        // Attempt to read foreign task's answer from `origin` conversation via task_watch(decision)
        do {
            _ = try await workspace.runTaskWatch(
                DesktopTaskWatchTool.Input(
                    action: "decision",
                    taskID: foreignTaskID,
                    text: nil,
                    binding: nil,
                    question: "是否导出机密报告？",
                    options: ["是", "否"],
                    recommendation: "否",
                    rationale: "核对归属",
                    decisionKey: "secret-key"
                ),
                owner: origin,
                prompt: ""
            )
            XCTFail("Cross-conversation taskID must be rejected before querying decision ledger")
        } catch {
            // Expected rejection
        }

        // Ambiguous target when 2 active background tasks belong to `origin` and taskID is nil
        for idx in 1...2 {
            let id = try await workspace.agentTasks.begin(
                conversationID: UUID(),
                title: "后台任务 \(idx)",
                source: .background,
                independentPolicy: true,
                cancel: {}
            )
            let rec = try await workspace.agentTasks.journal.change(id) {
                $0.background = DesktopBackgroundWork(origin: origin, request: "任务 \(idx)", deadline: Date().addingTimeInterval(600), maxRounds: 5, tools: true)
            }
            workspace.agentTasks.publish(rec)
        }
        do {
            _ = try await workspace.runTaskWatch(
                DesktopTaskWatchTool.Input(
                    action: "decision",
                    taskID: nil,
                    text: nil,
                    binding: nil,
                    question: "选哪一个？",
                    options: ["A", "B"],
                    recommendation: "A",
                    rationale: "更稳妥"
                ),
                owner: origin,
                prompt: ""
            )
            XCTFail("Ambiguous omitted taskID with multiple active tasks must be rejected")
        } catch {
            // Expected rejection
        }
    }

    // P1-02: 本地网关只采信认证设备 ID，正文 actorDeviceId 冲突时拒绝（普通问答与高风险均生效），未知来源不回填为本机
    func testP1_02_LocalGatewayUsesAuthenticatedDeviceIDAndRejectsMismatchedActor() async throws {
        let dir = try makeTempDir()
        let (workspace, _, scheduler, origin) = try await makeFixture(tempDir: dir)
        let paths = GatewayPaths(stateDir: dir.appendingPathComponent("gw"))
        let reporter = DesktopGatewayReporter(isEnabled: { false })
        let control = DesktopGatewayControl(paths: paths, tasks: workspace.agentTasks, reporter: reporter, scheduler: scheduler)
        control.workspace = workspace

        let runID = try await workspace.agentTasks.begin(conversationID: origin, title: "问答任务", cancel: {})
        try await workspace.agentTasks.requestApproval(
            runID: runID,
            approval: DesktopToolApproval(
                id: "ask-gw-1",
                name: "ask_user",
                arguments: #"{"question":"采用方案 A 还是 B？","options":["A","B"],"decision_key":"gw-choice-1"}"#,
                reason: "采用方案 A 还是 B？"
            )
        )
        let canonical = DesktopCloudMacBridge.canonicalApprovalId(runID: runID, toolCallId: "ask-gw-1")

        // Forged actorDeviceId != authenticated request.deviceId MUST be rejected even for ordinary ask_user!
        let forgedBody = try JSONEncoder().encode(DesktopApprovalResolveRequest(
            decision: "answer",
            answer: "A",
            actorDeviceId: "forged-other-device",
            actorPlatform: "ios"
        ))
        let forgedResponse = await control.handle(AmberControl.Request(
            action: .resolveApproval,
            deviceId: "authenticated-iphone-1",
            rawBody: String(decoding: forgedBody, as: UTF8.self),
            approvalId: canonical
        ))
        XCTAssertEqual(forgedResponse.status, 403, "Mismatched body actorDeviceId must be rejected on ordinary ask_user")
        XCTAssertEqual(workspace.agentTasks.records.first(where: { $0.id == runID })?.status, .waiting)

        // Valid authenticated device with nil actorDeviceId -> attributed to authenticated-iphone-1 (never local Mac)
        let validBody = try JSONEncoder().encode(DesktopApprovalResolveRequest(
            decision: "answer",
            answer: "A",
            actorDeviceId: nil,
            actorPlatform: "ios"
        ))
        let validResponse = await control.handle(AmberControl.Request(
            action: .resolveApproval,
            deviceId: "authenticated-iphone-1",
            rawBody: String(decoding: validBody, as: UTF8.self),
            approvalId: canonical
        ))
        XCTAssertEqual(validResponse.status, 200)
        let recorded = try XCTUnwrap(workspace.workDecisions.answeredDecision(taskID: runID, explicitKey: "gw-choice-1", question: "采用方案 A 还是 B？"))
        XCTAssertEqual(recorded.answeredByDeviceID, "authenticated-iphone-1")

        // Unknown remote actor must NOT fall back to local Mac device name
        let run2 = try await workspace.agentTasks.begin(conversationID: origin, title: "未知来源问答", cancel: {})
        try await workspace.agentTasks.requestApproval(
            runID: run2,
            approval: DesktopToolApproval(
                id: "ask-gw-2",
                name: "ask_user",
                arguments: #"{"question":"未知来源问题？","decision_key":"gw-choice-2"}"#,
                reason: "未知来源问题？"
            )
        )
        let res2 = await workspace.agentTasks.resolveRemoteDecision(
            runID: run2,
            toolID: "ask-gw-2",
            allow: true,
            answer: "好",
            fromCloud: false,
            actorDeviceID: nil
        )
        XCTAssertEqual(res2, .applied)
        let recorded2 = try XCTUnwrap(workspace.workDecisions.answeredDecision(taskID: run2, explicitKey: "gw-choice-2", question: "未知来源问题？"))
        XCTAssertNotEqual(recorded2.answeredByDeviceID, workspace.localExecutionDeviceName)
    }

    // P1-03: 任务看板不会把主聊待批工具错挂到另一项后台任务或盯守卡片上
    func testP1_03_BoardRowDoesNotMisbindMainChatApprovalToUnrelatedBackgroundOrWatchTask() async throws {
        let dir = try makeTempDir()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let source = StubWatchSource()
        let binding = DesktopWatchBinding(
            requirement: "盯守任务 A",
            hubID: "codex:hub-a",
            workItemID: "work:a",
            threadIDs: ["codex:child-a"],
            targetVersion: "v1",
            regression: "reg",
            observationSeconds: 30
        )
        source.value = DesktopWatchReceipt(
            workItemID: "work:a",
            ownerDeviceID: "mac-local-test",
            revision: 1,
            hub: .permission,
            threads: ["codex:child-a": .running],
            permissionTool: "synara_permission"
        )
        let (workspace, watches, _, origin) = try await makeFixture(tempDir: dir, watchSource: source, clock: { now })
        let watch = try await watches.start(binding, origin: origin)

        // Background task A has only a non-blocking decision reminder (NO formal DesktopToolApproval)
        let bgA = try await workspace.agentTasks.begin(conversationID: UUID(), title: "后台任务 A", source: .background, independentPolicy: true, cancel: {})
        let savedBgA = try await workspace.agentTasks.journal.change(bgA) {
            $0.background = DesktopBackgroundWork(origin: origin, request: "后台 A", deadline: now.addingTimeInterval(600), maxRounds: 10, tools: true)
        }
        workspace.agentTasks.publish(savedBgA)
        _ = workspace.workDecisions.raise(
            taskID: bgA,
            explicitKey: "bg-a-choice",
            question: "A 选哪个方案？",
            options: ["一", "二"],
            recommendation: "一",
            rationale: "理由"
        )

        // Main chat B has a waiting high-risk terminal approval on `origin`!
        let mainChatB = try await workspace.agentTasks.begin(conversationID: origin, title: "主聊 B", source: .chat, cancel: {})
        try await workspace.agentTasks.requestApproval(
            runID: mainChatB,
            approval: DesktopToolApproval(id: "term-b", name: "terminal_exec", arguments: #"{"command":"rm -rf /tmp/b"}"#, reason: "主聊 B 终端命令")
        )

        let board = workspace.boardItems(now: now)
        let watchRow = try XCTUnwrap(board.first { $0.id == "watch:\(watch.id.uuidString)" })
        let bgARow = try XCTUnwrap(board.first { $0.id == "bg:\(bgA.uuidString)" })

        // Cross-device board strips private conversationId & never carries mainChatB's approval
        XCTAssertNil(watchRow.approval)
        XCTAssertNil(bgARow.approval)
        XCTAssertNil(watchRow.conversationId)
        XCTAssertNil(bgARow.conversationId)

        // Even on local Mac board (`includePrivateDetails: true`) where conversationId is present for 「查看记录」,
        // `resolveLocalApproval` and `matchedWaitingRun` MUST NOT bind mainChatB's approval onto watchRow or bgARow!
        let localBoard = workspace.boardItems(now: now, includePrivateDetails: true)
        let localWatchRow = try XCTUnwrap(localBoard.first { $0.id == "watch:\(watch.id.uuidString)" })
        let localBgARow = try XCTUnwrap(localBoard.first { $0.id == "bg:\(bgA.uuidString)" })
        XCTAssertNil(DesktopBoard.resolveLocalApproval(for: localWatchRow, records: workspace.agentTasks.records))
        XCTAssertNil(DesktopBoard.resolveLocalApproval(for: localBgARow, records: workspace.agentTasks.records))
        let mainChatApproval = AmberControl.BoardItem.Approval(sessionKey: "", toolCallId: "term-b", tool: "terminal_exec", detail: nil, highRisk: true)
        XCTAssertNil(DesktopBoard.matchedWaitingRun(for: localWatchRow, approval: mainChatApproval, records: workspace.agentTasks.records))
        XCTAssertNil(DesktopBoard.matchedWaitingRun(for: localBgARow, approval: mainChatApproval, records: workspace.agentTasks.records))
    }

    // P1-04: 纯本机任务的私密正文、来源会话 ID 与审批详情不得泄漏至跨端快照或云端审批上报
    func testP1_04_LocalTaskPrivateContentDoesNotLeakIntoCrossDeviceSnapshotOrApprovalReport() async throws {
        let dir = try makeTempDir()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let secretPhrase = "机密短句-PHOENIX-991"
        let source = StubWatchSource()
        let binding = DesktopWatchBinding(
            requirement: "盯守 \(secretPhrase) 合同",
            hubID: "codex:hub-priv",
            workItemID: "work:priv-1",
            threadIDs: ["codex:p1"],
            targetVersion: "v1",
            regression: "隐私核对",
            observationSeconds: 30
        )
        source.value = DesktopWatchReceipt(
            workItemID: "work:priv-1",
            ownerDeviceID: "mac-local-test",
            revision: 1,
            hub: .running,
            threads: ["codex:p1": .running]
        )
        let (workspace, watches, scheduler, origin) = try await makeFixture(tempDir: dir, watchSource: source, clock: { now })
        _ = try await watches.start(binding, origin: origin)

        let transport = CaptureReportingTransport()
        let bridge = DesktopCloudMacBridge(
            tasks: workspace.agentTasks,
            scheduler: scheduler,
            boardProvider: { workspace.boardItems(now: now) },
            transportProvider: { transport },
            deviceIdProvider: { "mac-local-test" }
        )
        workspace.agentTasks.reportingBridge = bridge

        let bgID = try await workspace.agentTasks.begin(
            conversationID: UUID(),
            title: "整理 \(secretPhrase) 财务明细",
            source: .background,
            independentPolicy: true,
            cancel: {}
        )
        let savedBg = try await workspace.agentTasks.journal.change(bgID) {
            $0.background = DesktopBackgroundWork(origin: origin, request: "分析 \(secretPhrase)", deadline: now.addingTimeInterval(600), maxRounds: 10, tools: true)
        }
        workspace.agentTasks.publish(savedBg)
        try await workspace.agentTasks.requestApproval(
            runID: bgID,
            approval: DesktopToolApproval(
                id: "write-priv",
                name: "workspace_file_write",
                arguments: #"{"path":"secret.txt","content":"\#(secretPhrase)"}"#,
                reason: "写入 \(secretPhrase)"
            )
        )

        // Allow any async approval flush task to run
        try await Task.sleep(for: .milliseconds(80))

        // 1. Cross-device tasks snapshot must NOT contain raw private text or origin conversation ID
        let snapshot = bridge.buildTasksSnapshotRequest(nowMs: Int64(now.timeIntervalSince1970 * 1000))
        let snapshotJSON = String(decoding: try JSONEncoder().encode(snapshot), as: UTF8.self)
        XCTAssertFalse(snapshotJSON.contains(secretPhrase), "Cross-device snapshot leaked private local task content")
        XCTAssertFalse(snapshotJSON.lowercased().contains(origin.uuidString.lowercased()), "Cross-device snapshot leaked local origin conversation ID")

        // 2. Purely local background task approval must NOT be uploaded to cloud approval reporting
        let uploaded = transport.lock.withLock { transport.uploadedApprovals }
        XCTAssertTrue(uploaded.isEmpty, "Purely local background task approval must not be auto-uploaded to cloud")
    }

    // P1-05: 前台定向补充不破坏草稿、不夹带附件与引用，目标停止时中止不退回普通发送
    func testP1_05_ForegroundSupplementPreservesDraftAttachmentsReplyAndAbortsWhenStopping() async throws {
        let dir = try makeTempDir()
        let (workspace, _, _, origin) = try await makeFixture(tempDir: dir)
        let token = UUID()
        let generation = DesktopGeneration()
        let assistantID = UUID()
        workspace.activeTasks[token] = DesktopWorkspace.ActiveGeneration(
            startedAt: Date().addingTimeInterval(-30),
            token: token,
            conversationID: origin,
            title: "前台生成任务",
            userMessageID: workspace.conversations.first?.messages.first?.id,
            initialAssistantID: assistantID,
            run: generation,
            assistantID: assistantID,
            prefixIDs: [],
            ownedMessageIDs: [assistantID],
            usesTools: true,
            acceptsComposerFollowups: true,
            lastCheckpoint: Date()
        )
        workspace.activeTaskOrder = [token]
        workspace.generatingTaskIDs = [token]
        workspace.generatingConversationIDs = [origin]

        // User has unsent draft, attachment, and reply quote in the main composer
        let unsentAttachment = DesktopImportedDocument(
            id: UUID(), name: "draft-notes.md", sourceURL: nil, kind: .document,
            byteCount: 128, text: "未发附件内容", image: nil, pageCount: nil, note: nil
        )
        let unsentReply = DesktopReplyTo(
            conversationId: origin.uuidString.lowercased(),
            originLedgerId: "local:\(origin.uuidString.lowercased())",
            eventId: UUID().uuidString.lowercased(),
            role: "user",
            preview: "原有引用预览"
        )
        workspace.draft = "这是我还没写完的新问题草稿"
        workspace.pendingAttachments = [unsentAttachment]
        workspace.pendingReplyDrafts[origin] = unsentReply

        let fgItem = try XCTUnwrap(workspace.continuousWorkItems().first { $0.token == token })
        try await workspace.supplementWorkItem(fgItem, text: "顺便检查暗色主题对比度")

        // Draft, attachments, and reply quote MUST remain completely untouched!
        XCTAssertEqual(workspace.draft, "这是我还没写完的新问题草稿")
        XCTAssertEqual(workspace.pendingAttachments.map(\.id), [unsentAttachment.id])
        XCTAssertEqual(workspace.pendingReplyDrafts[origin], unsentReply)

        // Queued supplement must carry ONLY the plain supplement text and NO composer attachments/reply
        let queued = try XCTUnwrap(workspace.instructionQueue.last)
        XCTAssertEqual(queued.kind, .supplement)
        XCTAssertEqual(queued.runID, token)
        XCTAssertEqual(queued.text, "顺便检查暗色主题对比度")
        XCTAssertTrue(queued.attachments.isEmpty)
        XCTAssertNil(queued.replyTo)

        // When target is stopping, supplement must abort with error and NOT fall back to ordinary send
        workspace.stoppingTaskIDs.insert(token)
        let messageCountBefore = workspace.conversations.first?.messages.count ?? 0
        do {
            try await workspace.supplementWorkItem(fgItem, text: "已停止后不应发送")
            XCTFail("Supplement to a stopping task must throw and abort")
        } catch {
            // Expected abort
        }
        XCTAssertEqual(workspace.conversations.first?.messages.count, messageCountBefore)
        XCTAssertEqual(workspace.draft, "这是我还没写完的新问题草稿")
    }

    // P1-06: 远端已回答后，旧卡本地再提交不得覆盖答案或追加相反补充
    func testP1_06_StaleApprovalCardCannotOverwriteRemoteAnswerOrSendSupplement() async throws {
        let dir = try makeTempDir()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let (workspace, _, scheduler, origin) = try await makeFixture(tempDir: dir, clock: { now })

        let bgID = try await workspace.agentTasks.begin(
            conversationID: UUID(),
            title: "跨端决策任务",
            route: .roundtrip("rt-p1-06"),
            source: .background,
            independentPolicy: true,
            cancel: {}
        )
        let savedBg = try await workspace.agentTasks.journal.change(bgID) {
            $0.background = DesktopBackgroundWork(origin: origin, request: "构建并决定方案", deadline: now.addingTimeInterval(600), maxRounds: 10, tools: true)
        }
        workspace.agentTasks.publish(savedBg)
        try await workspace.agentTasks.requestApproval(
            runID: bgID,
            approval: DesktopToolApproval(
                id: "ask-stale-1",
                name: "ask_user",
                arguments: #"{"question":"采用哪种压缩算法？","options":["Zstd","Gzip"],"decision_key":"compress-algo"}"#,
                reason: "采用哪种压缩算法？"
            )
        )

        // Capture stale reminder before remote device answers
        let staleReminder = try XCTUnwrap(workspace.continuousWorkItems().first(where: { $0.taskID == bgID })?.decision)
        XCTAssertEqual(staleReminder.approvalID, "ask-stale-1")

        // Remote device answers "Zstd" first via cloud bridge
        let bridge = DesktopCloudMacBridge(
            tasks: workspace.agentTasks,
            scheduler: scheduler,
            boardProvider: { workspace.boardItems(now: now) },
            deviceIdProvider: { "mac-local-test" }
        )
        let canonical = DesktopCloudMacBridge.canonicalApprovalId(runID: bgID, toolCallId: "ask-stale-1")
        let outcome = await bridge.consumeResolution(DesktopSSEApprovalResolvedPayload(
            runId: bgID.uuidString.lowercased(),
            ownerDeviceId: "mac-local-test",
            trustedForeground: true,
            id: canonical,
            status: "answered",
            actorDeviceId: "iphone-remote-1",
            toolCallId: "ask-stale-1",
            answer: "Zstd",
            statusOnly: false
        ))
        XCTAssertEqual(outcome, .applied)

        // Now local stale card submits opposite answer "Gzip" -> must be ignored without overwriting or supplementing!
        let staleOutcome = try await workspace.answerWorkDecision(staleReminder, answer: "Gzip")
        XCTAssertEqual(staleOutcome, .alreadyResolved)

        let recorded = try XCTUnwrap(workspace.workDecisions.answeredDecision(taskID: bgID, explicitKey: "compress-algo", question: "采用哪种压缩算法？"))
        XCTAssertEqual(recorded.answer, "Zstd")
        XCTAssertEqual(recorded.answeredByDeviceID, "iphone-remote-1")
        let latestBg = try await workspace.agentTasks.journal.value(bgID)
        XCTAssertTrue(latestBg.background?.notes.isEmpty == true, "Stale approval card must not inject a conflicting supplement")
    }

    // P1-07: 未送达的答案不得提前标为已答，失败时保留提醒允许重试
    func testP1_07_UndeliveredDecisionAnswerIsNotMarkedAnsweredAndAllowsRetry() async throws {
        let dir = try makeTempDir()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let (workspace, _, _, origin) = try await makeFixture(tempDir: dir, clock: { now })

        let bgID = try await workspace.agentTasks.begin(conversationID: UUID(), title: "满队列后台任务", source: .background, independentPolicy: true, cancel: {})
        // Fill background.notes to 16 so supplement delivery MUST fail
        let fullNotes = (0..<16).map { DesktopMessage(role: .user, text: "已有补充 \($0)") }
        let savedBg = try await workspace.agentTasks.journal.change(bgID) {
            $0.background = DesktopBackgroundWork(
                origin: origin,
                request: "测试重试",
                deadline: now.addingTimeInterval(600),
                maxRounds: 10,
                tools: true,
                notes: fullNotes
            )
        }
        workspace.agentTasks.publish(savedBg)

        guard case .created(let reminder) = workspace.workDecisions.raise(
            taskID: bgID,
            explicitKey: "retry-delivery",
            question: "是否保留旧缓存？",
            options: ["保留", "清理"],
            recommendation: "保留",
            rationale: "避免冷启动"
        ) else {
            return XCTFail("Expected reminder")
        }

        // Delivery fails because notes queue is full -> throws, reminder MUST remain pending and NOT marked answered!
        do {
            _ = try await workspace.answerWorkDecision(reminder, answer: "保留")
            XCTFail("Undelivered answer must throw so UI preserves draft and shows error")
        } catch {
            // Expected delivery error
        }
        XCTAssertNil(workspace.workDecisions.answeredDecision(forKey: reminder.decisionKey), "Undelivered answer must not be marked answered")
        XCTAssertTrue(workspace.workDecisions.reminders.contains { $0.id == reminder.id && $0.isPending })

        // Once queue drains, retrying succeeds and marks answered
        _ = await workspace.agentTasks.updateBackground(bgID) { $0.notes.removeAll() }
        let retryOutcome = try await workspace.answerWorkDecision(reminder, answer: "保留")
        XCTAssertEqual(retryOutcome, .delivered)
        XCTAssertEqual(workspace.workDecisions.answeredDecision(forKey: reminder.decisionKey)?.answer, "保留")
        XCTAssertFalse(workspace.workDecisions.reminders.contains { $0.id == reminder.id })

        // Read-only gateway watch (no mcpServerID, no local waiter) must reject direct decision delivery and keep reminder pending
        let source = StubWatchSource()
        let binding = DesktopWatchBinding(
            requirement: "只读网关盯守",
            hubID: "codex:hub-ro",
            workItemID: "work:ro-1",
            threadIDs: ["codex:ro-t1"],
            targetVersion: "v1",
            regression: "reg",
            observationSeconds: 30
        )
        source.value = DesktopWatchReceipt(workItemID: "work:ro-1", ownerDeviceID: "mac-local-test", revision: 1, hub: .running, threads: ["codex:ro-t1": .running])
        let watches = DesktopTaskWatches(directory: dir.appendingPathComponent("schedules-ro"), deviceID: "mac-local-test", tasks: workspace.agentTasks, source: source, clock: { now })
        workspace.attachTaskWatches(watches)
        let roWatch = try await watches.start(binding, origin: origin)
        guard case .created(let roReminder) = workspace.workDecisions.raise(
            taskID: roWatch.id,
            workItemID: binding.workItemID,
            explicitKey: "ro-watch-choice",
            question: "只读盯守拍板？",
            recommendation: "A",
            rationale: "核验拒收"
        ) else {
            return XCTFail("Expected read-only watch reminder")
        }
        do {
            _ = try await workspace.answerWorkDecision(roReminder, answer: "A")
            XCTFail("Read-only gateway watch must not pretend decision was delivered")
        } catch {
            // Expected rejection
        }
        XCTAssertNil(workspace.workDecisions.answeredDecision(forKey: roReminder.decisionKey))
        XCTAssertTrue(workspace.workDecisions.reminders.contains { $0.id == roReminder.id && $0.isPending })
    }

    // P1-08: ask_user 整轮阻塞时不得宣称「其余推进中」，局部继续须有真实执行门控依据
    func testP1_08_AskUserBlockedRunNeverClaimsContinuingProgressAndPartialGateActuallyWaits() async throws {
        let dir = try makeTempDir()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let (workspace, _, _, origin) = try await makeFixture(tempDir: dir, clock: { now })

        // Case A: ask_user blocks the entire run (status == .waiting) -> must NOT claim 「其余推进中」
        let blockedRunID = try await workspace.agentTasks.begin(conversationID: UUID(), title: "整轮等待任务", source: .background, independentPolicy: true, cancel: {})
        let savedBlocked = try await workspace.agentTasks.journal.change(blockedRunID) {
            $0.background = DesktopBackgroundWork(origin: origin, request: "整轮任务", deadline: now.addingTimeInterval(600), maxRounds: 10, tools: true)
        }
        workspace.agentTasks.publish(savedBlocked)
        try await workspace.agentTasks.requestApproval(
            runID: blockedRunID,
            approval: DesktopToolApproval(
                id: "ask-block",
                name: "ask_user",
                arguments: #"{"question":"是否开启压缩？","recommendation":"开启","rationale":"省体积","continuing_part":"其余步骤继续"}"#,
                reason: "是否开启压缩？"
            )
        )
        let blockedItem = try XCTUnwrap(workspace.continuousWorkItems().first { $0.taskID == blockedRunID })
        XCTAssertEqual(blockedItem.stage, "等待拍板")
        XCTAssertFalse(blockedItem.stage.contains("其余推进中"), "An ask_user-blocked run must not falsely claim remaining work is running")

        // Case B: Non-blocking decision on an actually running background task shows continuing progress only while running,
        // and paused task does not claim continuing progress.
        let runningID = try await workspace.agentTasks.begin(conversationID: UUID(), title: "双分支任务", source: .background, independentPolicy: true, cancel: {})
        let savedRunning = try await workspace.agentTasks.journal.change(runningID) {
            $0.background = DesktopBackgroundWork(origin: origin, request: "双分支", deadline: now.addingTimeInterval(600), maxRounds: 10, tools: true)
        }
        workspace.agentTasks.publish(savedRunning)
        guard case .created(let reminder) = workspace.workDecisions.raise(
            taskID: runningID,
            explicitKey: "branch-b-gate",
            question: "分支 B 输出格式？",
            options: ["JSON", "CSV"],
            recommendation: "JSON",
            rationale: "结构完整",
            affectedPart: "分支 B 导出",
            continuingPart: "分支 A 统计"
        ) else {
            return XCTFail("Expected reminder")
        }
        let runningItem = try XCTUnwrap(workspace.continuousWorkItems().first { $0.taskID == runningID })
        XCTAssertEqual(runningItem.stage, "局部等待拍板 · 其余推进中")

        // When background task is paused, it must NOT claim 「其余推进中」
        _ = await workspace.agentTasks.updateBackground(runningID) { $0.paused = true }
        let pausedItem = try XCTUnwrap(workspace.continuousWorkItems().first { $0.taskID == runningID })
        XCTAssertFalse(pausedItem.stage.contains("其余推进中"))

        // Resume and answer delivers decision to running background task
        _ = await workspace.agentTasks.updateBackground(runningID) { $0.paused = false }
        let delivery = try await workspace.answerWorkDecision(reminder, answer: "JSON")
        XCTAssertEqual(delivery, .delivered)
        XCTAssertEqual(workspace.workDecisions.answeredDecision(forKey: reminder.decisionKey)?.answer, "JSON")
    }

    // P1-09: 已答记录带别名键达到清理阈值（249 -> 251）不得崩溃且重启后仍可查
    func testP1_09_AnsweredDecisionTrimWithAliasKeysDoesNotCrashPastThreshold() throws {
        let dir = try makeTempDir()
        var current = Date(timeIntervalSince1970: 1_800_000_000)
        let store = DesktopWorkDecisionStore(directory: dir, clock: { current })

        for i in 0..<249 {
            current.addTimeInterval(1)
            _ = store.recordAnswer(
                decisionKey: "explicit:key-\(i)",
                answer: "答案-\(i)",
                deviceID: "mac-1",
                question: "问题-\(i)"
            )
        }
        // Record 250th unique decision with explicit key AND workItemID -> inserts multiple alias keys pointing to same entry!
        current.addTimeInterval(1)
        let watchTaskID = UUID()
        store.recordApprovalResolution(
            taskID: watchTaskID,
            workItemID: "work:trim-test",
            approval: DesktopToolApproval(
                id: "ask-trim",
                name: "ask_user",
                arguments: #"{"question":"清理阈值边界问题？","decision_key":"trim-explicit-key"}"#,
                reason: "清理阈值边界问题？"
            ),
            allow: true,
            answer: "保留边界答案",
            actorDeviceID: "iphone-1"
        )
        // Also push past 250 unique entries to exercise actual eviction with alias keys present
        for j in 0..<5 {
            current.addTimeInterval(1)
            _ = store.recordAnswer(
                decisionKey: "explicit:overflow-\(j)",
                answer: "溢出答案-\(j)",
                deviceID: "mac-1",
                question: "溢出问题-\(j)"
            )
        }
        // Must survive without crashing and remain queryable after reload
        let reloaded = DesktopWorkDecisionStore(directory: dir, clock: { current })
        XCTAssertEqual(
            reloaded.answeredDecision(taskID: watchTaskID, workItemID: "work:trim-test", explicitKey: "trim-explicit-key", question: "清理阈值边界问题？")?.answer,
            "保留边界答案"
        )
        XCTAssertEqual(
            reloaded.answeredDecision(taskID: nil, workItemID: "work:trim-test", explicitKey: nil, question: "清理阈值边界问题？")?.answer,
            "保留边界答案"
        )
    }

    // P1-10: 无 background/token/workItem 的普通定时或独立运行任务点击「取消原任务」可真实取消
    func testP1_10_StandaloneNonBackgroundRunCancelActuallyCancelsTask() async throws {
        let dir = try makeTempDir()
        let (workspace, _, _, _) = try await makeFixture(tempDir: dir)
        var cancelled = false
        let scheduledConv = UUID()
        let runID = try await workspace.agentTasks.begin(
            conversationID: scheduledConv,
            title: "定时巡检工具任务",
            source: .scheduled,
            cancel: { cancelled = true }
        )

        let item = try XCTUnwrap(workspace.continuousWorkItems().first { $0.taskID == runID })
        XCTAssertEqual(item.capabilities.stopActionTitle, "取消原任务")
        try await workspace.stopWorkItem(item)
        XCTAssertTrue(cancelled, "Standalone/scheduled run cancel must invoke agentTasks.cancel")
        XCTAssertTrue(workspace.agentTasks.isCancelled(runID))
    }

    // P2-02: 暂停和中断的任务不得按运行中持有防睡眠断言
    func testP2_02_PausedAndInterruptedItemsDoNotHoldRunningBoardColumn() async throws {
        let dir = try makeTempDir()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let source = StubWatchSource()
        let binding = DesktopWatchBinding(
            requirement: "暂停盯守测试",
            hubID: "codex:hub-p2",
            workItemID: "work:p2-sleep",
            threadIDs: ["codex:t1"],
            targetVersion: "v1",
            regression: "reg",
            observationSeconds: 30
        )
        source.value = DesktopWatchReceipt(workItemID: "work:p2-sleep", ownerDeviceID: "mac-local-test", revision: 1, hub: .running, threads: ["codex:t1": .running])
        let (workspace, watches, _, origin) = try await makeFixture(tempDir: dir, watchSource: source, clock: { now })
        let watch = try await watches.start(binding, origin: origin)
        try watches.control(.pause, id: watch.id)

        let bgID = try await workspace.agentTasks.begin(conversationID: UUID(), title: "已暂停后台", source: .background, independentPolicy: true, cancel: {})
        let pausedBg = try await workspace.agentTasks.journal.change(bgID) {
            $0.background = DesktopBackgroundWork(origin: origin, request: "暂停", deadline: now.addingTimeInterval(600), maxRounds: 5, tools: true, paused: true)
        }
        workspace.agentTasks.publish(pausedBg)

        let board = workspace.boardItems(now: now)
        XCTAssertFalse(board.contains { $0.column == .running }, "Paused watch and paused background task must not report column == .running (prevents sleep)")
    }

    // P2-03: decision 动作校验非空 recommendation 与 rationale
    func testP2_03_DecisionToolRequiresRecommendationAndRationale() async throws {
        let dir = try makeTempDir()
        let (workspace, _, _, origin) = try await makeFixture(tempDir: dir)
        let bgID = try await workspace.agentTasks.begin(conversationID: UUID(), title: "校验推荐", source: .background, independentPolicy: true, cancel: {})
        let savedBg = try await workspace.agentTasks.journal.change(bgID) {
            $0.background = DesktopBackgroundWork(origin: origin, request: "测试", deadline: Date().addingTimeInterval(600), maxRounds: 5, tools: true)
        }
        workspace.agentTasks.publish(savedBg)

        do {
            _ = try await workspace.runTaskWatch(
                DesktopTaskWatchTool.Input(
                    action: "decision",
                    taskID: bgID,
                    text: nil,
                    binding: nil,
                    question: "缺少推荐和理由的问题？",
                    options: ["甲", "乙"],
                    recommendation: nil,
                    rationale: nil
                ),
                owner: origin,
                prompt: ""
            )
            XCTFail("task_watch(decision) must require non-empty recommendation and rationale")
        } catch {
            // Expected validation error
        }
    }

    // P2-04: 任务自然终态时自动清理孤儿提醒
    func testP2_04_NaturalTaskCompletionClearsOrphanedReminders() async throws {
        let dir = try makeTempDir()
        let (workspace, _, _, origin) = try await makeFixture(tempDir: dir)
        let bgID = try await workspace.agentTasks.begin(conversationID: UUID(), title: "自然结束任务", source: .background, independentPolicy: true, cancel: {})
        let savedBg = try await workspace.agentTasks.journal.change(bgID) {
            $0.background = DesktopBackgroundWork(origin: origin, request: "测试", deadline: Date().addingTimeInterval(600), maxRounds: 5, tools: true)
        }
        workspace.agentTasks.publish(savedBg)
        _ = workspace.workDecisions.raise(
            taskID: bgID,
            explicitKey: "orphan-check",
            question: "需要清理的提醒？",
            recommendation: "是",
            rationale: "任务结束后不应残留"
        )
        XCTAssertEqual(workspace.workDecisions.reminders.count, 1)

        await workspace.agentTasks.finish(bgID, status: .completed, result: "已完成")
        XCTAssertTrue(workspace.workDecisions.reminders.isEmpty, "Finishing a task naturally must clear its orphaned pending reminders")
    }

    // P2-06: 绑定多个子线程但仅收到部分回执时，分母按全部绑定子线程计算（不虚报 1/1）
    func testP2_06_WatchChildThreadDenominatorUsesAllBoundThreads() async throws {
        let dir = try makeTempDir()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let source = StubWatchSource()
        let binding = DesktopWatchBinding(
            requirement: "双子线程核验",
            hubID: "codex:hub-den",
            workItemID: "work:den-1",
            threadIDs: ["codex:w1", "codex:w2"],
            targetVersion: "v1",
            regression: "reg",
            observationSeconds: 30
        )
        // Only 1 of 2 bound threads has reported finished; w2 is missing from receipt.threads!
        source.value = DesktopWatchReceipt(
            workItemID: "work:den-1",
            ownerDeviceID: "mac-local-test",
            revision: 1,
            hub: .running,
            threads: ["codex:w1": .finished]
        )
        let (workspace, watches, _, origin) = try await makeFixture(tempDir: dir, watchSource: source, clock: { now })
        let watch = try await watches.start(binding, origin: origin)
        let item = try XCTUnwrap(workspace.continuousWorkItems().first { $0.taskID == watch.id })
        XCTAssertNotEqual(item.progressLabel, "1/1 子线程", "Missing bound thread must not shrink denominator to 1/1")
        XCTAssertEqual(item.progressLabel, "1/2 子线程")
    }

    // P2-07: 超长问题（>400 字）哈希一致且超长答案（>1000 字）复用不被静默截断
    func testP2_07_LongQuestionHashingAndLongAnswerReuseDoNotTruncate() throws {
        let dir = try makeTempDir()
        let store = DesktopWorkDecisionStore(directory: dir)
        let sharedPrefix = String(repeating: "公共背景说明", count: 80) // 480 chars
        let q1 = sharedPrefix + "——差异末尾方案甲"
        let q2 = sharedPrefix + "——差异末尾方案乙"
        let longAnswer = String(repeating: "详细执行约束条款；", count: 160) // 1440 chars
        let taskID = UUID()

        guard case .created(let r1) = store.raise(taskID: taskID, question: q1, recommendation: "甲", rationale: "理由") else {
            return XCTFail("Expected r1")
        }
        _ = store.recordAnswer(decisionKey: r1.decisionKey, answer: longAnswer, deviceID: "mac-1", taskID: taskID, question: q1)

        // Different question sharing 480-char prefix must NOT collide with q1!
        let outcome2 = store.raise(taskID: taskID, question: q2, recommendation: "乙", rationale: "理由")
        guard case .created = outcome2 else {
            return XCTFail("Long questions differing after 400 chars must not collide")
        }

        // Long answer (>1000 chars) must be preserved in full without silent truncation
        let cached = try XCTUnwrap(store.answeredDecision(taskID: taskID, question: q1))
        XCTAssertEqual(cached.answer, longAnswer)
    }

    // P2-01 & P2-05: 协作详情入口精确透传 collaborationRunID；切换提醒/任务时具备唯一身份隔离
    func testP2_01_And_P2_05_CollaborationRunIDForwardingAndDistinctDecisionIDs() async throws {
        let dir = try makeTempDir()
        let (workspace, _, _, origin) = try await makeFixture(tempDir: dir)
        let collabID = UUID()
        let collab = DesktopCollaborationRun(
            id: collabID,
            parentConversationID: origin,
            objective: "评审架构方案",
            isCouncil: true,
            createdAt: Date(),
            outputs: [],
            status: .running
        )
        let projected = DesktopContinuousWorkProjector.project(
            watches: [],
            inspectorRuns: [],
            agentRecords: [],
            collaborations: [collab],
            decisions: workspace.workDecisions,
            localDeviceName: "本机 Mac"
        )
        let item = try XCTUnwrap(projected.first { $0.kind == .collaboration })
        XCTAssertTrue(item.capabilities.canOpenDetail)
        XCTAssertEqual(item.collaborationRunID, collabID)

        var capturedRunID: UUID?
        let callback: (UUID?) -> Void = { capturedRunID = $0 }
        _ = DesktopWorkBar(workspace: workspace, onOpenCollaborations: callback)
        _ = DesktopContinuousWorkActionMenu(item: item, workspace: workspace, onStartSupplement: {}, onOpenCollaborations: callback)
        callback(item.collaborationRunID)
        XCTAssertEqual(capturedRunID, collabID)

        // Two distinct reminders carry distinct IDs used as SwiftUI `.id(decision.id)` identity keys
        let t1 = UUID()
        let t2 = UUID()
        guard case .created(let r1) = workspace.workDecisions.raise(taskID: t1, question: "问题 1", recommendation: "A", rationale: "理由 1"),
              case .created(let r2) = workspace.workDecisions.raise(taskID: t2, question: "问题 2", recommendation: "B", rationale: "理由 2") else {
            return XCTFail("Expected two distinct reminders")
        }
        XCTAssertNotEqual(r1.id, r2.id)
    }

    // MARK: - Pass 2 Fix Tests

    // Pass 2 P1-2: decisions-v1.json 损坏或高版本时禁止写盘覆盖原文件
    func testPass2_P1_02_CorruptOrFutureSchemaDecisionFileIsNeverOverwritten() throws {
        // Case A: Corrupt JSON
        let dirA = try makeTempDir()
        let fileA = dirA.appendingPathComponent("task-watch/decisions-v1.json")
        try FileManager.default.createDirectory(at: fileA.deletingLastPathComponent(), withIntermediateDirectories: true)
        let originalCorrupt = Data("{not valid json!!!".utf8)
        try originalCorrupt.write(to: fileA)

        let storeA = DesktopWorkDecisionStore(directory: dirA)
        XCTAssertTrue(storeA.persistenceBlocked)
        XCTAssertNotNil(storeA.errorMessage)
        _ = storeA.raise(taskID: UUID(), question: "新问题？", recommendation: "A", rationale: "理由")
        _ = storeA.recordAnswer(decisionKey: "explicit:k1", answer: "A", deviceID: "mac-1", question: "新问题？")
        XCTAssertEqual(try Data(contentsOf: fileA), originalCorrupt, "Corrupt decisions-v1.json must never be overwritten")
        XCTAssertNotNil(storeA.errorMessage)

        // Case B: Unsupported future schemaVersion
        let dirB = try makeTempDir()
        let fileB = dirB.appendingPathComponent("task-watch/decisions-v1.json")
        try FileManager.default.createDirectory(at: fileB.deletingLastPathComponent(), withIntermediateDirectories: true)
        let futurePayload = Data(#"{"schemaVersion":99,"reminders":[],"answered":{}}"#.utf8)
        try futurePayload.write(to: fileB)

        let storeB = DesktopWorkDecisionStore(directory: dirB)
        XCTAssertTrue(storeB.persistenceBlocked)
        XCTAssertNotNil(storeB.errorMessage)
        _ = storeB.raise(taskID: UUID(), question: "未来版本测试？", recommendation: "A", rationale: "理由")
        XCTAssertEqual(try Data(contentsOf: fileB), futurePayload, "Unsupported schemaVersion decisions-v1.json must never be overwritten")
    }

    // Pass 2 P1-3: 正式审批优先级高于拍板提醒，折叠细条不得被拍板提醒遮盖
    func testPass2_P1_03_CollapsedBarPrioritizesFormalApprovalOverDecisionReminder() async throws {
        let dir = try makeTempDir()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let (workspace, _, _, origin) = try await makeFixture(tempDir: dir, clock: { now })

        // Task A: waiting formal high-risk approval
        let formalID = try await workspace.agentTasks.begin(conversationID: UUID(), title: "删除临时目录", source: .background, independentPolicy: true, cancel: {})
        let formalRec = try await workspace.agentTasks.journal.change(formalID) {
            $0.background = DesktopBackgroundWork(origin: origin, request: "清理构建缓存", deadline: now.addingTimeInterval(600), maxRounds: 5, tools: true)
        }
        workspace.agentTasks.publish(formalRec)
        try await workspace.agentTasks.requestApproval(
            runID: formalID,
            approval: DesktopToolApproval(id: "term-p1-3", name: "terminal_exec", arguments: #"{"command":"rm -rf tmp"}"#, reason: "清理构建缓存")
        )

        // Task B: pending decision reminder
        let decisionID = try await workspace.agentTasks.begin(conversationID: UUID(), title: "文档排版", source: .background, independentPolicy: true, cancel: {})
        let decisionRec = try await workspace.agentTasks.journal.change(decisionID) {
            $0.background = DesktopBackgroundWork(origin: origin, request: "文档排版", deadline: now.addingTimeInterval(600), maxRounds: 5, tools: true)
        }
        workspace.agentTasks.publish(decisionRec)
        _ = workspace.workDecisions.raise(
            taskID: decisionID,
            explicitKey: "doc-style",
            question: "采用哪种字号？",
            options: ["大号", "紧凑"],
            recommendation: "紧凑",
            rationale: "信息密度高"
        )

        let items = workspace.continuousWorkItems()
        XCTAssertEqual(items.first?.taskID, formalID)
        XCTAssertTrue(items.first?.isWaitingApproval == true)
        XCTAssertFalse(
            DesktopWorkBar.collapsedShowsDecisionSlimBar(items: items),
            "Formal approval must take precedence over decision slim bar in collapsed mode"
        )
    }

    private func restorePersistedWatch(
        _ watch: DesktopTaskWatch,
        in directory: URL,
        watches: DesktopTaskWatches
    ) async throws {
        struct PersistedState: Encodable {
            let schemaVersion = 1
            let watches: [DesktopTaskWatch]
        }
        let stateFile = directory.appendingPathComponent("schedules/task-watch/state-v1.json")
        try FileManager.default.createDirectory(at: stateFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(PersistedState(watches: [watch])).write(to: stateFile, options: .atomic)
        await watches.restore()
    }

    // Pass 2 P1-4: .dialogue 补充失败抛错不标已答；Synara 外部盯守等外发获批确认后再记已答，拒绝则回退待答
    func testPass2_P1_04_DialogueErrorPropagatesAndExternalWatchWaitsForApprovalBeforeMarkingAnswered() async throws {
        let dir = try makeTempDir()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let (workspace, watches, _, origin) = try await makeFixture(tempDir: dir, clock: { now })

        // Part 1: .dialogue task without macDialogue coordinator -> supplement & answerWorkDecision MUST throw!
        let dlgConv = UUID()
        let dlgID = try await workspace.agentTasks.begin(conversationID: dlgConv, title: "跨端对话任务", source: .delegation, cancel: {})
        workspace.dialogueWorkItemByConversation[dlgConv] = "wi-dialogue-fail"
        guard case .created(let dlgReminder) = workspace.workDecisions.raise(
            taskID: dlgID,
            workItemID: "wi-dialogue-fail",
            explicitKey: "dlg-fail-key",
            question: "跨端选择？",
            recommendation: "甲",
            rationale: "理由"
        ) else {
            return XCTFail("Expected dialogue reminder")
        }
        do {
            _ = try await workspace.answerWorkDecision(dlgReminder, answer: "甲")
            XCTFail("Undelivered .dialogue supplement must throw instead of silently marking answered")
        } catch {
            // Expected failure
        }
        XCTAssertNil(workspace.workDecisions.answeredDecision(forKey: dlgReminder.decisionKey))
        XCTAssertTrue(workspace.workDecisions.reminders.contains { $0.id == dlgReminder.id && $0.isPending })

        // Part 2: Synara external MCP watch -> queued as .pendingApproval ("待批准发送"), NOT marked answered until receipt confirms!
        let mcpBinding = DesktopWatchBinding(
            requirement: "外部 Synara MCP 盯守",
            hubID: "synara-hub-1",
            workItemID: "work:mcp-p1-4",
            threadIDs: ["t-1"],
            targetVersion: "v1",
            regression: "回归",
            observationSeconds: 30,
            mcpServerID: UUID(),
            projectID: "proj-1"
        )
        let mcpWatch = DesktopTaskWatch(
            id: UUID(),
            sessionID: UUID(),
            originConversationID: origin,
            ownerDeviceID: "mac-local-test",
            binding: mcpBinding,
            deadline: now.addingTimeInterval(3600),
            createdAt: now,
            phase: .working,
            revision: 1
        )
        try await restorePersistedWatch(mcpWatch, in: dir, watches: watches)
        guard case .created(let mcpReminder) = workspace.workDecisions.raise(
            taskID: mcpWatch.id,
            workItemID: mcpBinding.workItemID,
            explicitKey: "mcp-choice-1",
            question: "外部流水线选用哪个通道？",
            options: ["灰度", "全量"],
            recommendation: "灰度",
            rationale: "风险可控"
        ) else {
            return XCTFail("Expected MCP watch reminder")
        }
        let queuedOutcome = try await workspace.answerWorkDecision(mcpReminder, answer: "灰度")
        XCTAssertEqual(queuedOutcome, .queuedForApproval)
        XCTAssertNil(workspace.workDecisions.answeredDecision(forKey: mcpReminder.decisionKey), "Must NOT mark answered before external send approval & delivery")
        let pendingItem = try XCTUnwrap(workspace.continuousWorkItems().first { $0.taskID == mcpWatch.id })
        XCTAssertEqual(pendingItem.stage, "待批准发送")
        XCTAssertTrue(pendingItem.decision?.isPendingApproval == true)
        let supID = try XCTUnwrap(pendingItem.decision?.pendingSupplementID)

        // If external send approval is denied -> reverts back to .pending, still unanswered!
        watches.onSupplementSettled?(mcpWatch.id, supID, false, "未获批准")
        XCTAssertNil(workspace.workDecisions.answeredDecision(forKey: mcpReminder.decisionKey))
        XCTAssertTrue(workspace.workDecisions.reminders.contains { $0.id == mcpReminder.id && $0.isPending })

        // User retries and external send is approved & confirmed -> now permanently recorded as answered!
        _ = try await workspace.answerWorkDecision(mcpReminder, answer: "灰度")
        let supID2 = try XCTUnwrap(workspace.workDecisions.reminders.first(where: { $0.id == mcpReminder.id })?.pendingSupplementID)
        watches.onSupplementSettled?(mcpWatch.id, supID2, true, nil)
        XCTAssertEqual(workspace.workDecisions.answeredDecision(forKey: mcpReminder.decisionKey)?.answer, "灰度")
        XCTAssertFalse(workspace.workDecisions.reminders.contains { $0.id == mcpReminder.id })
    }

    // Pass 2 P1-5: 后台任务仅开放非阻塞 task_watch(decision) 声明，可为本任务发决策提醒且不放松审批硬边界
    func testPass2_P1_05_BackgroundTaskDecisionSchemaIsRestrictedAndCallableForOwnTask() async throws {
        let dir = try makeTempDir()
        let (workspace, _, _, origin) = try await makeFixture(tempDir: dir)

        // Verify backgroundDecisionDeclaration schema restricts action exclusively to ["decision"]
        let schema = DesktopTaskWatchTool.backgroundDecisionDeclaration.parametersJSON
        XCTAssertTrue(schema.contains(#""enum":["decision"]"#))
        XCTAssertFalse(schema.contains(#""start""#))
        XCTAssertFalse(schema.contains(#""stop""#))

        let bgID = try await workspace.agentTasks.begin(conversationID: UUID(), title: "后台分析任务", source: .background, independentPolicy: true, cancel: {})
        let bgRec = try await workspace.agentTasks.journal.change(bgID) {
            $0.background = DesktopBackgroundWork(origin: origin, request: "后台分析", deadline: Date().addingTimeInterval(600), maxRounds: 8, tools: true)
        }
        workspace.agentTasks.publish(bgRec)

        let rawJSON = try await workspace.runTaskWatch(
            DesktopTaskWatchTool.Input(
                action: "decision",
                taskID: bgID,
                text: nil,
                binding: nil,
                question: "是否按季度拆分图表？",
                options: ["按季度", "按月"],
                recommendation: "按季度",
                rationale: "趋势更清晰",
                decisionKey: "chart-granularity",
                affectedPart: "图表输出",
                continuingPart: "其余数据清洗继续"
            ),
            owner: origin,
            prompt: "",
            runID: bgID
        )
        let decoded = try JSONDecoder().decode([String: String].self, from: Data(rawJSON.utf8))
        XCTAssertEqual(decoded["status"], "pending")
        let item = try XCTUnwrap(workspace.continuousWorkItems().first { $0.taskID == bgID })
        XCTAssertEqual(item.stage, "局部等待拍板 · 其余推进中")
    }

    // Pass 2 P2-2: 暂停或中断时，计时冻结在 pausedAt 不随时间继续增长
    func testPass2_P2_02_ElapsedClockFreezesWhenPaused() {
        let started = Date(timeIntervalSince1970: 1_800_000_000)
        let pausedAt = started.addingTimeInterval(95) // 01:35
        let muchLater = started.addingTimeInterval(900) // 15:00

        XCTAssertEqual(
            DesktopWorkElapsedClock.displayedDuration(startedAt: started, isPaused: true, pausedAt: pausedAt, now: muchLater),
            "01:35",
            "Paused task clock must remain frozen at pausedAt instead of ticking"
        )
        XCTAssertEqual(
            DesktopWorkElapsedClock.displayedDuration(startedAt: started, isPaused: false, pausedAt: pausedAt, now: muchLater),
            "15:00"
        )
    }

    // Pass 2 P2-5: 去掉 250 条硬上限改为按时间过期；本机盯守审批归入 .needsYou；重启清理孤儿提醒
    func testPass2_P2_05_TimeBasedExpirationLocalWatchApprovalBoardColumnAndStartupOrphanCleanup() async throws {
        // 1. Time-based expiration (no 250-entry hard cap!)
        let dir = try makeTempDir()
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        let store = DesktopWorkDecisionStore(directory: dir, clock: { now }, answeredRetentionInterval: 3600)
        for i in 0..<280 {
            now.addTimeInterval(1)
            _ = store.recordAnswer(decisionKey: "explicit:many-\(i)", answer: "答-\(i)", deviceID: "mac-1", question: "问-\(i)")
        }
        XCTAssertEqual(store.answered.count, 280, "Must retain >250 recent entries without an arbitrary 250 count cap")

        // Advance clock past retention interval -> old entries expire cleanly
        now.addTimeInterval(4000)
        _ = store.recordAnswer(decisionKey: "explicit:fresh", answer: "新答", deviceID: "mac-1", question: "新问")
        XCTAssertEqual(store.answered.count, 1)
        XCTAssertNotNil(store.answeredDecision(forKey: "explicit:fresh"))

        // 2. Local watch send approval places watch row into .needsYou column on board
        let (workspace, watches, _, origin) = try await makeFixture(tempDir: dir, clock: { now })
        let mcpBinding = DesktopWatchBinding(
            requirement: "盯守审批看板分栏",
            hubID: "synara-hub-b",
            workItemID: "work:board-approval",
            threadIDs: ["t-b"],
            targetVersion: "v1",
            regression: "reg",
            observationSeconds: 30,
            mcpServerID: UUID(),
            projectID: "proj-b"
        )
        let watch = DesktopTaskWatch(
            id: UUID(),
            sessionID: UUID(),
            originConversationID: origin,
            ownerDeviceID: "mac-local-test",
            binding: mcpBinding,
            deadline: now.addingTimeInterval(3600),
            createdAt: now,
            phase: .working,
            revision: 1
        )
        try await restorePersistedWatch(watch, in: dir, watches: watches)
        _ = try await workspace.agentTasks.begin(id: watch.id, conversationID: origin, title: "盯守发送审批", cancel: {})
        try await workspace.agentTasks.requestApproval(
            runID: watch.id,
            approval: DesktopToolApproval(id: "watch-send-1", name: "task_watch_action", arguments: "{}", reason: "发送跟进")
        )
        let board = workspace.boardItems(now: now)
        let watchBoardRow = try XCTUnwrap(board.first { $0.id == "watch:\(watch.id.uuidString)" })
        XCTAssertEqual(watchBoardRow.column, .needsYou, "Watch waiting on local send approval must be placed in .needsYou")

        // 3. Startup cleanup prunes orphaned reminders (e.g. dead/interrupted foreground task without background)
        let deadForegroundID = UUID()
        _ = workspace.workDecisions.raise(taskID: deadForegroundID, question: "死掉的前台提醒？", recommendation: "A", rationale: "理由")
        _ = workspace.workDecisions.raise(taskID: watch.id, workItemID: mcpBinding.workItemID, question: "活跃盯守提醒？", recommendation: "B", rationale: "理由")
        XCTAssertEqual(workspace.workDecisions.reminders.count, 2)
        workspace.pruneOrphanedWorkDecisions()
        XCTAssertEqual(workspace.workDecisions.reminders.map(\.taskID), [watch.id], "Orphaned reminder must be pruned while active watch reminder stays")
    }

    // MARK: - Re-Review 914aaaed2 Fix Tests

    // R-P1-1: 真实 DesktopAgentExecutor 链路：后台任务调 task_watch(decision) 不弹审批卡，而后台调写入工具仍须逐次审批
    func testReReview_P1_01_BackgroundExecutorRunsDecisionWithoutApprovalWhileWriteStillRequiresApproval() async throws {
        let dir = try makeTempDir()
        let (workspace, _, scheduler, origin) = try await makeFixture(tempDir: dir)
        let suiteName = "amber.test.r-p1-1.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        let mcp = DesktopMCPManager(store: DesktopMCPStore(defaults: defaults, credentials: DesktopMemoryCredentials()))
        let provider = DesktopAgentProvider(
            text: DesktopKMPProvider(),
            tasks: workspace.agentTasks,
            files: workspace.files,
            knowledge: workspace.knowledge,
            mcp: mcp,
            collaborations: workspace.collaborations,
            searchSettings: workspace.searchSettings,
            plugins: workspace.plugins
        )
        provider.scheduler = scheduler
        provider.controlWorkspace = workspace

        let bgSession = UUID()
        let bgID = try await workspace.agentTasks.begin(
            conversationID: bgSession,
            title: "真实执行器后台任务",
            source: .background,
            independentPolicy: true,
            cancel: {}
        )
        let savedBg = try await workspace.agentTasks.journal.change(bgID) {
            $0.background = DesktopBackgroundWork(origin: origin, request: "后台分析与写入", deadline: Date().addingTimeInterval(600), maxRounds: 8, tools: true)
        }
        workspace.agentTasks.publish(savedBg)

        // 1. task_watch(action: "decision") through real DesktopAgentExecutor MUST succeed without approval card!
        let decisionArgs = #"{"action":"decision","question":"是否生成二级索引？","options":["生成","暂不生成"],"recommendation":"生成","rationale":"加快查询","continuingPart":"其余汇总继续"}"#
        let decisionRes = try await provider.executeToolForTesting(
            runID: bgID,
            owner: bgSession,
            name: DesktopTaskWatchTool.name,
            argumentsJSON: decisionArgs,
            callID: "bg-dec-1",
            approvalPolicy: .background,
            isBackgroundTask: true
        )
        XCTAssertTrue(decisionRes.succeeded, "Background task_watch(decision) must NOT be blocked by backgroundWrite: \(decisionRes.message)")
        let afterDecision = try XCTUnwrap(workspace.agentTasks.records.first { $0.id == bgID })
        XCTAssertEqual(afterDecision.status, .running)
        XCTAssertNil(afterDecision.approval)
        XCTAssertEqual(workspace.workDecisions.reminders.count, 1)

        // 2. Write tool on the exact same background task MUST STILL require formal per-action approval!
        let writeRes = try await provider.executeToolForTesting(
            runID: bgID,
            owner: bgSession,
            name: "workspace_file_write",
            argumentsJSON: #"{"path":"result.txt","content":"hello"}"#,
            callID: "bg-write-1",
            approvalPolicy: .background,
            isBackgroundTask: true
        )
        XCTAssertFalse(writeRes.succeeded)
        XCTAssertTrue(writeRes.message.hasPrefix("needs_approval:"), "Background write tool must still require approval, got: \(writeRes.message)")
        let afterWrite = try XCTUnwrap(workspace.agentTasks.records.first { $0.id == bgID })
        XCTAssertEqual(afterWrite.status, .waiting)
        XCTAssertEqual(afterWrite.approval?.name, "workspace_file_write")
    }

    func testWorkBarQuickAcceptRecommendationOnlyWhenExplicitlyPresent() async throws {
        let dir = try makeTempDir()
        let (workspace, _, _, origin) = try await makeFixture(tempDir: dir)
        let bgID = try await workspace.agentTasks.begin(
            conversationID: UUID(),
            title: "拍板推荐回归",
            source: .background,
            independentPolicy: true,
            cancel: {}
        )
        let savedBg = try await workspace.agentTasks.journal.change(bgID) {
            $0.background = DesktopBackgroundWork(origin: origin, request: "分析方案", deadline: Date().addingTimeInterval(600), maxRounds: 8, tools: true)
        }
        workspace.agentTasks.publish(savedBg)

        // 1. Explicit recommendation present -> quick-accept returns trimmed recommendation
        guard case .created(let withRec) = workspace.workDecisions.raise(
            taskID: bgID,
            explicitKey: "wb-with-rec",
            question: "采用哪种同步策略？",
            options: ["以最新修订号优先", "保留双方变更待合并"],
            recommendation: "  以最新修订号优先  ",
            rationale: "状态字段天然幂等"
        ) else {
            return XCTFail("Expected reminder with recommendation")
        }
        XCTAssertEqual(DesktopWorkBar.quickAcceptRecommendation(for: withRec), "以最新修订号优先")
        XCTAssertTrue(DesktopWorkBar.collapsedShowsDecisionSlimBar(items: workspace.continuousWorkItems()))
        _ = DesktopWorkBar(workspace: workspace, initialCollapsed: true)

        // 2. No recommendation (nil) with non-empty options -> MUST NOT guess options.first
        workspace.workDecisions.clearReminder(id: withRec.id)
        guard case .created(let withoutRec) = workspace.workDecisions.raise(
            taskID: bgID,
            explicitKey: "wb-without-rec",
            question: "优先处理哪一项？",
            options: ["方案 A", "方案 B"],
            recommendation: nil,
            rationale: nil
        ) else {
            return XCTFail("Expected reminder without recommendation")
        }
        XCTAssertNil(
            DesktopWorkBar.quickAcceptRecommendation(for: withoutRec),
            "WorkBar slim decision strip must NOT fall back to options.first when recommendation is nil"
        )
        XCTAssertTrue(DesktopWorkBar.collapsedShowsDecisionSlimBar(items: workspace.continuousWorkItems()))
        _ = DesktopWorkBar(workspace: workspace, initialCollapsed: true)

        // 3. Whitespace-only recommendation with non-empty options -> MUST return nil
        var blankRec = withoutRec
        blankRec.recommendation = "   \n\t  "
        XCTAssertNil(
            DesktopWorkBar.quickAcceptRecommendation(for: blankRec),
            "WorkBar slim decision strip must NOT fall back to options.first when recommendation is blank"
        )
    }

    // R-P1-2: 外部盯守 .notSent 重试清 sendFailure、.unknown 保留待确认可收晚到回执、手动新补充覆盖旧待批自动退回
    func testReReview_P1_02_ExternalWatchNotSentRetryUnknownLateAckAndSupplementOverwrite() async throws {
        let dir = try makeTempDir()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let (workspace, watches, _, origin) = try await makeFixture(tempDir: dir, clock: { now })

        let mcpBinding = DesktopWatchBinding(
            requirement: "外部 Synara MCP 盯守恢复验证",
            hubID: "synara-hub-r2",
            workItemID: "work:mcp-r-p1-2",
            threadIDs: ["t-r2"],
            targetVersion: "v2",
            regression: "回归",
            observationSeconds: 30,
            mcpServerID: UUID(),
            projectID: "proj-r2"
        )
        // Simulate watch that just suffered a `.notSent` failure (`awaitingReceipt == nil`, `sendFailure != nil`)
        let failedWatch = DesktopTaskWatch(
            id: UUID(),
            sessionID: UUID(),
            originConversationID: origin,
            ownerDeviceID: "mac-local-test",
            binding: mcpBinding,
            deadline: now.addingTimeInterval(3600),
            createdAt: now,
            phase: .working,
            revision: 1,
            sendFailure: "跟进未送达，请检查权限后暂停再恢复，重新确认"
        )
        try await restorePersistedWatch(failedWatch, in: dir, watches: watches)

        guard case .created(let reminder) = workspace.workDecisions.raise(
            taskID: failedWatch.id,
            workItemID: mcpBinding.workItemID,
            explicitKey: "r-p1-2-choice",
            question: "选择哪条发布通道？",
            options: ["灰度", "全量"],
            recommendation: "灰度",
            rationale: "先小流量验证"
        ) else {
            return XCTFail("Expected reminder")
        }

        // Case A: Retrying answer after `.notSent` MUST clear stale `sendFailure` so reconcile is not deadlocked!
        let outcome = try await workspace.answerWorkDecision(reminder, answer: "灰度")
        XCTAssertEqual(outcome, .queuedForApproval)
        let refreshedWatch = try XCTUnwrap(watches.watches.first { $0.id == failedWatch.id })
        XCTAssertNil(refreshedWatch.sendFailure, "Retrying supplement when awaitingReceipt == nil must clear old sendFailure")
        let sup1 = try XCTUnwrap(refreshedWatch.supplementID)

        // Case C: Overwriting supplement via manual `control(.supplement)` while waiting approval MUST revert old reminder to `.pending`!
        try watches.control(.supplement, id: failedWatch.id, text: "中途手动新补充")
        let afterOverwrite = try XCTUnwrap(watches.watches.first { $0.id == failedWatch.id })
        XCTAssertNotEqual(afterOverwrite.supplementID, sup1)
        XCTAssertTrue(
            workspace.workDecisions.reminders.contains { $0.id == reminder.id && $0.isPending },
            "Overwriting supplement while awaiting approval must revert old pendingApproval reminder to pending"
        )
        XCTAssertNil(workspace.workDecisions.answeredDecision(forKey: reminder.decisionKey))

        // Case B: Re-submit decision -> enters `.pendingApproval`; even if unknown outcome leaves awaitingReceipt, late ACK still confirms!
        _ = try await workspace.answerWorkDecision(reminder, answer: "灰度")
        let sup2 = try XCTUnwrap(watches.watches.first(where: { $0.id == failedWatch.id })?.supplementID)
        XCTAssertTrue(workspace.workDecisions.reminders.contains { $0.id == reminder.id && $0.isPendingApproval })
        watches.onSupplementSettled?(failedWatch.id, sup2, true, nil)
        XCTAssertEqual(workspace.workDecisions.answeredDecision(forKey: reminder.decisionKey)?.answer, "灰度")
        XCTAssertFalse(workspace.workDecisions.reminders.contains { $0.id == reminder.id })
    }

    // R-P2-2: 展开面板正式审批卡排在拍板卡前面
    func testReReview_P2_02_ExpandedPanelOrdersFormalApprovalBeforeDecisionCard() async throws {
        let dir = try makeTempDir()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let (workspace, _, _, origin) = try await makeFixture(tempDir: dir, clock: { now })

        let formalID = try await workspace.agentTasks.begin(conversationID: UUID(), title: "审批任务 A", source: .background, independentPolicy: true, cancel: {})
        let formalRec = try await workspace.agentTasks.journal.change(formalID) {
            $0.background = DesktopBackgroundWork(origin: origin, request: "清理目录", deadline: now.addingTimeInterval(600), maxRounds: 5, tools: true)
        }
        workspace.agentTasks.publish(formalRec)
        try await workspace.agentTasks.requestApproval(
            runID: formalID,
            approval: DesktopToolApproval(id: "term-r-p2-2", name: "terminal_exec", arguments: #"{"command":"rm -rf tmp"}"#, reason: "清理目录")
        )

        let decID = try await workspace.agentTasks.begin(conversationID: UUID(), title: "拍板任务 B", source: .background, independentPolicy: true, cancel: {})
        let decRec = try await workspace.agentTasks.journal.change(decID) {
            $0.background = DesktopBackgroundWork(origin: origin, request: "排版", deadline: now.addingTimeInterval(600), maxRounds: 5, tools: true)
        }
        workspace.agentTasks.publish(decRec)
        _ = workspace.workDecisions.raise(taskID: decID, question: "选字号？", recommendation: "紧凑", rationale: "信息密")

        let bgC = try await workspace.agentTasks.begin(conversationID: UUID(), title: "运行任务 C", source: .background, independentPolicy: true, cancel: {})
        let recC = try await workspace.agentTasks.journal.change(bgC) {
            $0.background = DesktopBackgroundWork(origin: origin, request: "采样", deadline: now.addingTimeInterval(600), maxRounds: 5, tools: true)
        }
        workspace.agentTasks.publish(recC)

        let items = workspace.continuousWorkItems()
        XCTAssertEqual(
            DesktopWorkBar.expandedSectionOrder(items: items),
            ["formal_approval", "decision", "tasks"],
            "Expanded panel must place formal approval cards before decision cards"
        )
    }

    // R-P2-3: 盯守暂停时记录 pausedAt，冻结计时保持暂停时刻而不回跳 00:00
    func testReReview_P2_03_PausedWatchFreezesAtPausedAtInsteadOfZero() async throws {
        let dir = try makeTempDir()
        var current = Date(timeIntervalSince1970: 1_800_000_000)
        let source = StubWatchSource()
        let binding = DesktopWatchBinding(
            requirement: "暂停计时验证盯守",
            hubID: "codex:hub-pause",
            workItemID: "work:pause-clock",
            threadIDs: ["codex:p1"],
            targetVersion: "v1",
            regression: "reg",
            observationSeconds: 30
        )
        source.value = DesktopWatchReceipt(workItemID: "work:pause-clock", ownerDeviceID: "mac-local-test", revision: 1, hub: .running, threads: ["codex:p1": .running])
        let (workspace, watches, _, origin) = try await makeFixture(tempDir: dir, watchSource: source, clock: { current })
        let watch = try await watches.start(binding, origin: origin)

        // Advance 95 seconds, then pause watch
        current.addTimeInterval(95)
        try watches.control(.pause, id: watch.id)
        let pausedWatch = try XCTUnwrap(watches.watches.first { $0.id == watch.id })
        XCTAssertEqual(pausedWatch.pausedAt, current)

        // Advance another 800 seconds -> projected item clock stays frozen at 01:35 (not 00:00!)
        current.addTimeInterval(800)
        let projected = try XCTUnwrap(workspace.continuousWorkItems().first { $0.taskID == watch.id })
        XCTAssertTrue(projected.isPaused)
        XCTAssertEqual(
            DesktopWorkElapsedClock.displayedDuration(startedAt: projected.startedAt, isPaused: projected.isPaused, pausedAt: projected.updatedAt, now: current),
            "01:35",
            "Paused watch clock must freeze at pausedAt (01:35), never jump back to 00:00"
        )

        // Resuming clears pausedAt
        try watches.control(.resume, id: watch.id)
        XCTAssertNil(watches.watches.first(where: { $0.id == watch.id })?.pausedAt)
    }

    // MARK: - Re-Review ac47fe193 Fix Test (R2-P1-1)

    @MainActor
    private final class ExternalMCPTestChannel: IOSMcpHTTPTransport {
        let root: URL
        let project = "project-r2"
        let hubID = "codex:hub"
        let workItemID: String
        var messages: [[String: String]] = []
        var reads = 0
        var sends: [String] = []

        init(root: URL, workItemID: String) {
            self.root = root
            self.workItemID = workItemID
        }

        func sendJSONRPC(_ payload: [String: Any], to config: IOSMcpServerConfig) async throws -> IOSMcpHTTPResponse {
            let result: [String: Any]
            switch payload["method"] as? String {
            case "initialize":
                result = ["protocolVersion": "2025-11-25", "capabilities": [:], "serverInfo": ["name": "test", "version": "1"]]
            case "tools/list":
                result = ["tools": ["synara_read_task", "synara_wait_for_task", "synara_send_message"].map { ["name": $0, "inputSchema": ["type": "object"]] }]
            case "tools/call":
                let params = try XCTUnwrap(payload["params"] as? [String: Any])
                let args = try XCTUnwrap(params["arguments"] as? [String: Any])
                let id = try XCTUnwrap(args["threadId"] as? String)
                var body: [String: Any]
                if params["name"] as? String == "synara_send_message" {
                    let key = try XCTUnwrap(args["requestId"] as? String)
                    sends.append(key)
                    let messageID = "external:\(UUID()):message"
                    messages.append(["messageId": messageID, "role": "user", "text": args["message"] as? String ?? ""])
                    body = ["threadId": id, "messageId": messageID]
                } else {
                    let isHub = id == hubID
                    reads += 1
                    let rows: [[String: Any]] = messages.map {
                        ["messageId": $0["messageId"]!, "role": $0["role"]!, "text": $0["text"]!, "truncated": false]
                    }
                    body = [
                        "threadId": id,
                        "projectId": project,
                        "status": isHub ? "idle" : "working",
                        "latestTurnState": "completed",
                        "archived": false,
                        "envMode": "worktree",
                        "worktreePath": root.appendingPathComponent(id).path,
                        "updatedAt": Date(timeIntervalSince1970: Double(1_800_000_000 + reads)).ISO8601Format(),
                        "messages": isHub ? rows : []
                    ]
                    if !isHub {
                        body["creationSource"] = "synara_mcp"
                        body["sourceThreadId"] = hubID
                        body["workItemId"] = workItemID
                    }
                }
                let text = String(decoding: try JSONSerialization.data(withJSONObject: body), as: UTF8.self)
                result = ["content": [["type": "text", "text": text]]]
            default:
                throw IOSMcpClientError.invalidResponse
            }
            return IOSMcpHTTPResponse(status: 200, body: try JSONSerialization.data(withJSONObject: [
                "jsonrpc": "2.0", "id": payload["id"]!, "result": result
            ]))
        }

        func sendJSONRPCNotification(_ payload: [String: Any], to config: IOSMcpServerConfig) async throws -> IOSMcpHTTPResponse {
            IOSMcpHTTPResponse(status: 202)
        }
    }

    private func waitUntil(_ condition: @escaping @MainActor () -> Bool, timeoutSeconds: Double = 4.0) async throws {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while !condition() {
            if Date() >= deadline {
                XCTFail("Timed out waiting for condition")
                return
            }
            try await Task.sleep(for: .milliseconds(15))
        }
    }

    // R2-P1-1: 暂停再恢复、以及退出重启期间撤回审批，不得把 `.pendingApproval` 误退为未答；恢复/重启后再批准并收 ACK 应正常记为已答
    func testReReview2_P1_01_PauseResumeAndRestartPreservePendingApprovalUntilAck() async throws {
        // --- Scenario A: Pause -> withdrawApproval -> Resume -> Re-approve -> ACK ---
        do {
            let dir = try makeTempDir()
            var now = Date(timeIntervalSince1970: 1_800_000_000)
            let (workspace, watches, _, origin) = try await makeFixture(tempDir: dir, clock: { now })
            let suiteName = "amber.test.r2.mcp.a.\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suiteName)!
            defaults.removePersistentDomain(forName: suiteName)
            let channel = ExternalMCPTestChannel(root: dir, workItemID: "work:r2-pause")
            let mcpStore = DesktopMCPStore(defaults: defaults, credentials: DesktopMemoryCredentials())
            let server = DesktopMCPServer(name: "synara-r2", transport: .stdio, command: "/test", arguments: ["mcp", "serve"])
            try mcpStore.upsert(server)
            let mcpManager = DesktopMCPManager(store: mcpStore, transportFactory: { _ in channel })
            try await mcpManager.connect(id: server.id)
            watches.external = DesktopSynaraWatchMCP(manager: mcpManager, deviceID: "mac-local-test", clock: { now })

            let binding = DesktopWatchBinding(
                requirement: "外部盯守暂停恢复验证",
                hubID: channel.hubID,
                workItemID: channel.workItemID,
                threadIDs: ["codex:child-r2"],
                targetVersion: "v2",
                regression: "reg",
                observationSeconds: 30,
                mcpServerID: server.id,
                projectID: channel.project
            )
            let watch = try await watches.start(binding, origin: origin)
            // First approval is claim ownership; approve it so watch enters working state
            try await waitUntil { workspace.agentTasks.records.first(where: { $0.id == watch.id })?.approval != nil }
            _ = await workspace.agentTasks.decide(runID: watch.id, allow: true)?.value
            try await waitUntil { channel.sends.count == 1 }
            watches.tick(event: true)
            try await waitUntil { watches.watches.first(where: { $0.id == watch.id })?.awaitingReceipt == nil }

            // Raise decision reminder & user answers -> enters `.pendingApproval` and pops supplement send approval
            guard case .created(let reminder) = workspace.workDecisions.raise(
                taskID: watch.id,
                workItemID: binding.workItemID,
                explicitKey: "r2-pause-choice",
                question: "暂停恢复测试选择？",
                options: ["方案甲", "方案乙"],
                recommendation: "方案甲",
                rationale: "理由"
            ) else { return XCTFail("Expected reminder") }

            let queued = try await workspace.answerWorkDecision(reminder, answer: "方案甲")
            XCTAssertEqual(queued, .queuedForApproval)
            let supID = try XCTUnwrap(watches.watches.first(where: { $0.id == watch.id })?.supplementID)
            try await waitUntil { workspace.agentTasks.records.first(where: { $0.id == watch.id })?.approval != nil }

            // Pause withdraws approval -> reminder MUST stay `.pendingApproval` with same `supID`!
            try watches.control(.pause, id: watch.id)
            try await waitUntil { workspace.agentTasks.records.first(where: { $0.id == watch.id })?.approval == nil }
            try await Task.sleep(for: .milliseconds(40))
            let afterPause = try XCTUnwrap(workspace.workDecisions.reminders.first { $0.id == reminder.id })
            XCTAssertEqual(afterPause.status, .pendingApproval, "Pausing watch must keep reminder in .pendingApproval")
            XCTAssertEqual(afterPause.pendingSupplementID, supID)

            // Resume re-pops approval -> approve -> receipt ACK -> MUST record as answered!
            now.addTimeInterval(10)
            try watches.control(.resume, id: watch.id)
            try await waitUntil { workspace.agentTasks.records.first(where: { $0.id == watch.id })?.approval != nil }
            _ = await workspace.agentTasks.decide(runID: watch.id, allow: true)?.value
            try await waitUntil { channel.sends.count == 2 }
            watches.tick(event: true)
            try await waitUntil { workspace.workDecisions.answeredDecision(forKey: reminder.decisionKey) != nil }
            XCTAssertEqual(workspace.workDecisions.answeredDecision(forKey: reminder.decisionKey)?.answer, "方案甲")
            XCTAssertFalse(workspace.workDecisions.reminders.contains { $0.id == reminder.id })
        }

        // --- Scenario B: Shutdown -> Restart -> Re-approve -> ACK ---
        do {
            let dir = try makeTempDir()
            var now = Date(timeIntervalSince1970: 1_800_010_000)
            let (workspace1, watches1, _, origin) = try await makeFixture(tempDir: dir, clock: { now })
            let suiteName = "amber.test.r2.mcp.b.\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suiteName)!
            defaults.removePersistentDomain(forName: suiteName)
            let channel = ExternalMCPTestChannel(root: dir, workItemID: "work:r2-restart")
            let mcpStore = DesktopMCPStore(defaults: defaults, credentials: DesktopMemoryCredentials())
            let server = DesktopMCPServer(name: "synara-r2-b", transport: .stdio, command: "/test", arguments: ["mcp", "serve"])
            try mcpStore.upsert(server)
            let mcpManager = DesktopMCPManager(store: mcpStore, transportFactory: { _ in channel })
            try await mcpManager.connect(id: server.id)
            watches1.external = DesktopSynaraWatchMCP(manager: mcpManager, deviceID: "mac-local-test", clock: { now })

            let binding = DesktopWatchBinding(
                requirement: "外部盯守重启恢复验证",
                hubID: channel.hubID,
                workItemID: channel.workItemID,
                threadIDs: ["codex:child-r2-b"],
                targetVersion: "v2",
                regression: "reg",
                observationSeconds: 30,
                mcpServerID: server.id,
                projectID: channel.project
            )
            let watch = try await watches1.start(binding, origin: origin)
            try await waitUntil { workspace1.agentTasks.records.first(where: { $0.id == watch.id })?.approval != nil }
            _ = await workspace1.agentTasks.decide(runID: watch.id, allow: true)?.value
            try await waitUntil { channel.sends.count == 1 }
            watches1.tick(event: true)
            try await waitUntil { watches1.watches.first(where: { $0.id == watch.id })?.awaitingReceipt == nil }

            guard case .created(let reminder) = workspace1.workDecisions.raise(
                taskID: watch.id,
                workItemID: binding.workItemID,
                explicitKey: "r2-restart-choice",
                question: "重启恢复测试选择？",
                options: ["保留", "重建"],
                recommendation: "保留",
                rationale: "理由"
            ) else { return XCTFail("Expected reminder") }

            _ = try await workspace1.answerWorkDecision(reminder, answer: "保留")
            let supID = try XCTUnwrap(watches1.watches.first(where: { $0.id == watch.id })?.supplementID)
            try await waitUntil { workspace1.agentTasks.records.first(where: { $0.id == watch.id })?.approval != nil }

            // Shutdown withdraws approval -> must NOT revert `.pendingApproval` on disk!
            watches1.shutdown()
            try await waitUntil { workspace1.agentTasks.records.first(where: { $0.id == watch.id })?.approval == nil }
            try await Task.sleep(for: .milliseconds(40))
            XCTAssertEqual(workspace1.workDecisions.reminders.first(where: { $0.id == reminder.id })?.status, .pendingApproval)

            // Restart with fresh workspace, decision store, and watches reading from the same `dir`
            now.addTimeInterval(15)
            let (workspace2, watches2, _, _) = try await makeFixture(tempDir: dir, clock: { now })
            workspace2.primaryConversationID = origin
            watches2.external = DesktopSynaraWatchMCP(manager: mcpManager, deviceID: "mac-local-test", clock: { now })
            watches2.permitted = { _ in true }
            await watches2.restore()

            let reloadedReminder = try XCTUnwrap(workspace2.workDecisions.reminders.first { $0.id == reminder.id })
            XCTAssertEqual(reloadedReminder.status, .pendingApproval, "Reloaded reminder after restart must stay .pendingApproval")
            XCTAssertEqual(reloadedReminder.pendingSupplementID, supID)

            // Approval re-pops after restore -> approve -> ACK -> MUST record as answered!
            try await waitUntil { workspace2.agentTasks.records.first(where: { $0.id == watch.id })?.approval != nil }
            _ = await workspace2.agentTasks.decide(runID: watch.id, allow: true)?.value
            try await waitUntil { channel.sends.count == 2 }
            watches2.tick(event: true)
            try await waitUntil { workspace2.workDecisions.answeredDecision(forKey: reminder.decisionKey) != nil }
            XCTAssertEqual(workspace2.workDecisions.answeredDecision(forKey: reminder.decisionKey)?.answer, "保留")
            XCTAssertFalse(workspace2.workDecisions.reminders.contains { $0.id == reminder.id })
        }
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
        outputURL: URL,
        colorScheme: ColorScheme = .light
    ) async throws {
        let controller = NSHostingController(
            rootView: view
                .frame(width: size.width, height: size.height)
                .environment(\.colorScheme, colorScheme)
        )
        let window = NSWindow(contentViewController: controller)
        window.appearance = NSAppearance(named: colorScheme == .dark ? .darkAqua : .aqua)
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

        // Screenshot 6: 深色模式（上方默认深色细条，下方点「其他…」展开的深色拍板卡 + 「+3 个任务」）
        try await renderToPNG(
            VStack(spacing: 14) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("深色模式 · 默认拍板细条")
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
                    Text("深色模式 · 展开完整选项与任务入口")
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
            outputURL: outDir.appendingPathComponent("06-dark-mode-work-bar.png"),
            colorScheme: .dark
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

        // Verify all 6 files exist
        for name in [
            "01-running-multi-expanded.png",
            "02-waiting-decision.png",
            "03-collapsed-capsule.png",
            "04-coexist-voice-call.png",
            "05-inspector-detail-panel.png",
            "06-dark-mode-work-bar.png"
        ] {
            let path = outDir.appendingPathComponent(name).path
            XCTAssertTrue(FileManager.default.fileExists(atPath: path), "Missing screenshot: \(name)")
        }
        _ = watch
    }
}
#endif
