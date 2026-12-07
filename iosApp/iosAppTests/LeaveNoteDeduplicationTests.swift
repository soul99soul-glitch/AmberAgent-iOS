import Foundation
import XCTest
@preconcurrency import Shared
@testable import iosApp

@MainActor
private final class WakeFallbackFakeNotificationCenter: IOSLocalNotificationCenter {
    var status: IOSLocalNotificationAuthorization = .allowed
    var requests: [IOSLocalNotificationRequest] = []
    var removedPending: [[String]] = []
    var removedDelivered: [[String]] = []

    func authorization() async -> IOSLocalNotificationAuthorization { status }
    func requestAuthorization() async throws -> Bool { status == .allowed }
    func add(_ request: IOSLocalNotificationRequest) async throws {
        requests.removeAll { $0.identifier == request.identifier }
        requests.append(request)
    }
    func pendingRequestIdentifiers() async -> [String] { requests.map(\.identifier) }
    func removePendingRequests(identifiers: [String]) {
        removedPending.append(identifiers)
        requests.removeAll { identifiers.contains($0.identifier) }
    }
    func deliveredRequestIdentifiers() async -> [String] { [] }
    func removeDeliveredRequests(identifiers: [String]) {
        removedDelivered.append(identifiers)
    }
    func updateTaskCompletionSound(enabled: Bool) async throws {}
}

@MainActor
final class LeaveNoteDeduplicationTests: XCTestCase {

    private func makeUTCStore(clock: @escaping () -> Int64) -> (AgentNotesStore, URL) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("LeaveNoteDedupTests-\(UUID().uuidString)")
        let file = dir.appendingPathComponent("agent_notes.json")
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(secondsFromGMT: 0)!
        let store = AgentNotesStore(storageFileURL: file, clock: clock, calendar: utc)
        return (store, dir)
    }

    func testLeaveNoteGuidanceAndSchemaIncludeGuardrailsAndFields() throws {
        XCTAssertTrue(LeaveNoteToolCatalog.guidancePrompt.contains("STRICTLY FORBIDDEN"))
        XCTAssertTrue(LeaveNoteToolCatalog.guidancePrompt.contains("dedup_key"))
        XCTAssertTrue(LeaveNoteToolCatalog.guidancePrompt.contains("明确目标"))

        let schemaText = try XCTUnwrap(LeaveNoteToolCatalog.declaration.parametersJsonSchema())
        let schemaData = try XCTUnwrap(schemaText.data(using: .utf8))
        let schemaObj = try XCTUnwrap(try JSONSerialization.jsonObject(with: schemaData) as? [String: Any])
        let props = try XCTUnwrap(schemaObj["properties"] as? [String: Any])
        XCTAssertNotNil(props["title"])
        XCTAssertNotNil(props["body"])
        XCTAssertNotNil(props["dedup_key"])
        XCTAssertNotNil(props["category"])
        XCTAssertNotNil(props["user_requested"])
    }

    func testDedupKeyBlocksDuplicateWithin72HoursEvenWhenArchivedAndAllowsAfterWindow() throws {
        var nowMs: Int64 = 1_796_400_000_000
        let hourMs: Int64 = 3_600_000
        let (store, dir) = makeUTCStore { nowMs }
        defer { try? FileManager.default.removeItem(at: dir) }

        let firstResp = LeaveNoteToolService.execute(
            arguments: #"{"title":"明天体检前记得禁食","body":"明早体检，今晚 22 点后别再吃喝，身份证装包里。","dedup_key":"todo:checkup-1213","category":"reminder"}"#,
            conversationId: nil,
            notesStore: store
        )
        let firstObj = try XCTUnwrap(ChatToolCallParsing.jsonObject(firstResp))
        XCTAssertEqual(firstObj["ok"] as? Bool, true)
        XCTAssertEqual(firstObj["status"] as? String, "posted")
        let noteDict = try XCTUnwrap(firstObj["note"] as? [String: Any])
        XCTAssertEqual(noteDict["dedup_key"] as? String, "todo:checkup-1213")
        XCTAssertEqual(noteDict["category"] as? String, "reminder")
        let firstId = try XCTUnwrap(noteDict["id"] as? String)

        // Archive the first note; duplicate within 72h must still be blocked.
        XCTAssertTrue(store.archive(firstId))
        nowMs += 24 * hourMs

        let dupResp = LeaveNoteToolService.execute(
            arguments: #"{"title":"完全不同的标题但同 dedup_key","body":"再次提醒体检","dedup_key":"todo:checkup-1213","category":"reminder"}"#,
            conversationId: nil,
            notesStore: store
        )
        let dupObj = try XCTUnwrap(ChatToolCallParsing.jsonObject(dupResp))
        XCTAssertEqual(dupObj["ok"] as? Bool, false)
        XCTAssertEqual(dupObj["error"] as? String, "duplicate_note")
        XCTAssertEqual(dupObj["reason"] as? String, "dedup_key")
        XCTAssertEqual(dupObj["existing_note_id"] as? String, firstId)

        // After 72h window expires, the same dedup_key is allowed again.
        nowMs += 49 * hourMs
        let afterWindowResp = LeaveNoteToolService.execute(
            arguments: #"{"title":"体检报告出炉复查提醒","body":"可以查看报告并核对指标了。","dedup_key":"todo:checkup-1213","category":"followup"}"#,
            conversationId: nil,
            notesStore: store
        )
        let afterWindowObj = try XCTUnwrap(ChatToolCallParsing.jsonObject(afterWindowResp))
        XCTAssertEqual(afterWindowObj["ok"] as? Bool, true)
        XCTAssertEqual(store.listActive().count, 1)
    }

    func testNormalizedTitleSimilarityBlocksNearDuplicatesWithin72Hours() throws {
        var nowMs: Int64 = 1_796_400_000_000
        let (store, dir) = makeUTCStore { nowMs }
        defer { try? FileManager.default.removeItem(at: dir) }

        XCTAssertGreaterThanOrEqual(
            AgentNotesStore.titleSimilarity("**Q3项目周例会会前准备**", "Q3项目周例会准备"),
            AgentNotesStore.titleSimilarityThreshold
        )
        XCTAssertLessThan(
            AgentNotesStore.titleSimilarity("明天体检前禁食提醒", "本周餐饮预算超支分析"),
            AgentNotesStore.titleSimilarityThreshold
        )

        let first = LeaveNoteToolService.execute(
            arguments: #"{"title":"**Q3项目周例会会前准备**","body":"补充了新的影像议题。"}"#,
            conversationId: nil,
            notesStore: store
        )
        XCTAssertEqual(ChatToolCallParsing.jsonObject(first)?["ok"] as? Bool, true)

        nowMs += 6 * 3_600_000
        let similar = LeaveNoteToolService.execute(
            arguments: #"{"title":"Q3项目周例会准备","body":"再来一条类似的会议准备。"}"#,
            conversationId: nil,
            notesStore: store
        )
        let similarObj = try XCTUnwrap(ChatToolCallParsing.jsonObject(similar))
        XCTAssertEqual(similarObj["ok"] as? Bool, false)
        XCTAssertEqual(similarObj["error"] as? String, "duplicate_note")
        XCTAssertEqual(similarObj["reason"] as? String, "similar_title")

        // Distinct topic succeeds.
        let distinct = LeaveNoteToolService.execute(
            arguments: #"{"title":"周五航班值机已开放","body":"可以提前选座。","category":"discovery"}"#,
            conversationId: nil,
            notesStore: store
        )
        XCTAssertEqual(ChatToolCallParsing.jsonObject(distinct)?["ok"] as? Bool, true)
        XCTAssertEqual(store.listActive().count, 2)
    }

    func testAutoNoteDailyQuotaCapsAtThreeAllowsUserRequestedAndResetsNextDay() throws {
        // 2026-12-08 09:00:00 UTC
        var nowMs: Int64 = 1_796_720_400_000
        let (store, dir) = makeUTCStore { nowMs }
        defer { try? FileManager.default.removeItem(at: dir) }

        let titles = ["体检前禁食提醒", "航班值机窗口开启", "季度报销截止倒计时"]
        for title in titles {
            nowMs += 60_000
            let resp = LeaveNoteToolService.execute(
                arguments: #"{"title":"\#(title)","body":"具体说明：\#(title)","category":"insight"}"#,
                conversationId: nil,
                notesStore: store
            )
            XCTAssertEqual(ChatToolCallParsing.jsonObject(resp)?["ok"] as? Bool, true)
        }

        // 4th automatic note on the same day is blocked by daily quota.
        nowMs += 60_000
        let blocked = LeaveNoteToolService.execute(
            arguments: #"{"title":"第四条自动发现","body":"今天已经发了三条自动便签。","category":"discovery"}"#,
            conversationId: nil,
            notesStore: store
        )
        let blockedObj = try XCTUnwrap(ChatToolCallParsing.jsonObject(blocked))
        XCTAssertEqual(blockedObj["ok"] as? Bool, false)
        XCTAssertEqual(blockedObj["error"] as? String, "daily_quota_exceeded")
        XCTAssertEqual(blockedObj["limit"] as? Int, AgentNotesStore.maxAutoNotesPerDay)

        // Explicit user-requested note bypasses the automatic daily cap.
        nowMs += 60_000
        let userRequested = LeaveNoteToolService.execute(
            arguments: #"{"title":"用户主动要求记下的购物清单","body":"牛奶、鸡蛋、酸奶","user_requested":true}"#,
            conversationId: nil,
            notesStore: store
        )
        XCTAssertEqual(ChatToolCallParsing.jsonObject(userRequested)?["ok"] as? Bool, true)
        XCTAssertEqual(store.listActive().count, 4)

        // Next calendar day resets automatic daily quota.
        nowMs += 24 * 3_600_000
        let nextDay = LeaveNoteToolService.execute(
            arguments: #"{"title":"次日全新洞察卡片","body":"新的一天配额已重置。","category":"insight"}"#,
            conversationId: nil,
            notesStore: store
        )
        XCTAssertEqual(ChatToolCallParsing.jsonObject(nextDay)?["ok"] as? Bool, true)
        XCTAssertEqual(store.listActive().count, 5)
    }

    func testWakeScheduleDualGuaranteeSyncsCloudWakeupAndLocalFallbackWithSharedRequestID() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("WakeDualTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = IOSWakeTaskStore(fileURL: dir.appendingPathComponent("wake.json"))
        let now = Date(timeIntervalSince1970: 1_796_720_400)
        let scheduler = IOSWakeScheduler(store: store, now: { now })
        let center = WakeFallbackFakeNotificationCenter()
        let conversationID = UUID().uuidString.lowercased()
        let userMessage = IOSChatForegroundFixtures.userMessage("明天晚上 9 点提醒我禁食准备体检")
        let fireAt = now.addingTimeInterval(3_600)
        let fireAtISO = ISO8601DateFormatter().string(from: fireAt)

        var syncedRequests: [CloudProactiveWakeupCreateRequest] = []
        var cancelledCloudIDs: [String] = []

        let tool = UIMessagePart.Tool(
            toolCallId: "call-remind-1",
            toolName: IOSWakeToolCatalog.schedule,
            input: #"{"title":"明早体检前禁食提醒","prompt":"提醒用户今晚 22 点后禁食禁水并带好身份证","fire_at":"\#(fireAtISO)"}"#,
            output: [],
            approvalState: ToolApprovalState.Auto.shared,
            streamIndex: nil,
            metadata: nil
        )

        // Call twice with the same runID + toolCallId to verify idempotent deduplication.
        for _ in 0..<2 {
            let raw = await IOSWakeToolExecutor.execute(
                tool: tool,
                runID: "run-dual-1",
                conversationID: conversationID,
                messages: [userMessage],
                scheduler: scheduler,
                cloudWakeupSync: { request in
                    syncedRequests.append(request)
                    return CloudProactiveWakeupRecord(
                        id: request.id ?? "wk_ios_created",
                        kind: request.kind,
                        title: request.title,
                        detail: request.detail,
                        checkPrompt: request.checkPrompt,
                        triggerAtEpochMs: request.triggerAtEpochMs,
                        userRequested: request.userRequested,
                        sourceConversationId: request.sourceConversationId
                    )
                },
                localNotificationCenter: center,
                now: { now }
            )
            let obj = try XCTUnwrap(ChatToolCallParsing.jsonObject(raw))
            XCTAssertEqual(obj["ok"] as? Bool, true)
            XCTAssertEqual(obj["cloud_wakeup_synced"] as? Bool, true)
            XCTAssertEqual(obj["local_notification_fallback_scheduled"] as? Bool, true)
        }

        let expectedRequestID = "run-dual-1:call-remind-1"
        let expectedLocalID = IOSWakeToolExecutor.localFallbackNotificationIdentifier(forRequestID: expectedRequestID)
        let expectedCloudID = IOSWakeToolExecutor.cloudWakeupIdentifier(forRequestID: expectedRequestID)

        XCTAssertEqual(store.tasks.count, 1)
        XCTAssertEqual(center.requests.count, 1, "Shared requestID must prevent duplicate local fallback notifications")
        XCTAssertEqual(center.requests.first?.identifier, expectedLocalID)
        XCTAssertEqual(center.requests.first?.userInfo["wakeRequestID"], expectedRequestID)
        XCTAssertEqual(syncedRequests.first?.id, expectedCloudID)
        XCTAssertEqual(syncedRequests.first?.requestId, expectedRequestID)
        XCTAssertEqual(syncedRequests.first?.userRequested, true)

        // Cancelling removes both local fallback notification and cloud wakeup.
        let taskID = try XCTUnwrap(store.tasks.first?.id)
        let cancelTool = UIMessagePart.Tool(
            toolCallId: "call-cancel-1",
            toolName: IOSWakeToolCatalog.cancel,
            input: #"{"task_id":"\#(taskID)"}"#,
            output: [],
            approvalState: ToolApprovalState.Auto.shared,
            streamIndex: nil,
            metadata: nil
        )
        let cancelRaw = await IOSWakeToolExecutor.execute(
            tool: cancelTool,
            runID: "run-dual-2",
            conversationID: conversationID,
            messages: [userMessage],
            scheduler: scheduler,
            cloudWakeupCancel: { id in cancelledCloudIDs.append(id) },
            localNotificationCenter: center,
            now: { now }
        )
        XCTAssertEqual(ChatToolCallParsing.jsonObject(cancelRaw)?["ok"] as? Bool, true)
        XCTAssertTrue(center.requests.isEmpty)
        XCTAssertEqual(cancelledCloudIDs, [expectedCloudID])
    }

    func testProactiveInsightSignalBridgeForwardsEpisodeAndTimedTodoCandidates() async throws {
        let nc = NotificationCenter()
        let nowMs: Int64 = 1_796_720_400_000
        var uploadedBatches: [[ProactiveFollowupCandidate]] = []

        let bridge = ProactiveInsightSignalBridge(
            notificationCenter: nc,
            nowMs: { nowMs },
            uploader: { batch in
                uploadedBatches.append(batch)
                return ProactiveFollowupUploadResponse(accepted: batch.count, skipped: 0)
            }
        )
        bridge.startObserving()
        defer { bridge.stopObserving() }

        // 1. Episode sealed notification triggers candidate upload.
        let epCandidate = ProactiveFollowupCandidate(
            id: "fu_ep_001",
            kind: .careCheckin,
            subject: "12月13日京东门诊体检",
            contextHint: "前一晚22点后禁食禁水，需跟医生提下午乏力",
            windowStartMs: nowMs + 3_600_000,
            windowEndMs: nowMs + 7_200_000,
            needsWebCheck: false,
            sourceEpisodeId: "ep_001"
        )
        nc.post(
            name: .amberEpisodeSealedForProactive,
            object: nil,
            userInfo: [ProactiveInsightSignalBridge.candidatesUserInfoKey: [epCandidate]]
        )
        for _ in 0..<20 where uploadedBatches.isEmpty {
            await Task.yield()
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(uploadedBatches.count, 1)
        XCTAssertEqual(uploadedBatches.first?.first?.id, "fu_ep_001")
        XCTAssertEqual(uploadedBatches.first?.first?.kind, .careCheckin)

        // Re-posting identical candidate is deduplicated in memory.
        let dupAccepted = await bridge.report(candidates: [epCandidate])
        XCTAssertEqual(dupAccepted, 0)
        XCTAssertEqual(uploadedBatches.count, 1)

        // 2. Timed PersonalTodo notification triggers candidate upload; untimed/done todos produce nil.
        let untimed = PersonalTodoItem(id: "todo-plain", title: "普通无时间待办", createdAtMs: nowMs, updatedAtMs: nowMs)
        XCTAssertNil(ProactiveInsightSignalBridge.candidate(from: untimed, nowMs: nowMs))

        let timedTodo = PersonalTodoItem(
            id: "todo-checkup-1",
            title: "12月13日京东门诊体检",
            note: "前一晚 22:00 后禁食禁水，带身份证",
            kind: .todo,
            completed: false,
            createdAtMs: nowMs,
            updatedAtMs: nowMs,
            dueAtMs: nowMs + 48 * 3_600_000,
            remindAtMs: nowMs + 36 * 3_600_000,
            conversationId: "conv-main"
        )
        nc.post(
            name: .amberPersonalTodoTimedItemSaved,
            object: nil,
            userInfo: [ProactiveInsightSignalBridge.todoItemUserInfoKey: timedTodo]
        )
        for _ in 0..<20 where uploadedBatches.count < 2 {
            await Task.yield()
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(uploadedBatches.count, 2)
        let uploadedTodo = try XCTUnwrap(uploadedBatches.last?.first)
        XCTAssertEqual(uploadedTodo.id, "fu_todo_todo-checkup-1")
        XCTAssertEqual(uploadedTodo.windowStartMs, nowMs + 36 * 3_600_000)
        XCTAssertEqual(uploadedTodo.windowEndMs, nowMs + 48 * 3_600_000)
    }

    func testEpisodeSignalRetriesOnceAfterCloudBecomesAvailable() async {
        enum TestError: Error { case offline }
        let now: Int64 = 1_796_720_400_000
        var attempts = 0
        let bridge = ProactiveInsightSignalBridge(nowMs: { now }, uploader: { batch in
            attempts += 1
            if attempts == 1 { throw TestError.offline }
            return ProactiveFollowupUploadResponse(accepted: batch.count)
        })
        let candidate = ProactiveFollowupCandidate(
            id: "fu_retry", kind: .openQuestion, subject: "核对交付", contextHint: "等待更新",
            windowStartMs: now, windowEndMs: now + 3_600_000
        )

        let first = await bridge.report(candidates: [candidate], retryOnFailure: true)
        XCTAssertEqual(first, 0)
        await bridge.retryPendingEpisodeCandidates()
        await bridge.retryPendingEpisodeCandidates()

        XCTAssertEqual(attempts, 2)
    }

    func testDueOnlyCandidateKeepsAStableWindowAndDropsExpiredDeadline() throws {
        let now: Int64 = 1_796_720_400_000
        let due = now + 3_600_000
        let todo = PersonalTodoItem(id: "deadline", title: "提交材料", createdAtMs: now, updatedAtMs: now, dueAtMs: due)
        let first = try XCTUnwrap(ProactiveInsightSignalBridge.candidate(from: todo, nowMs: now))
        let later = try XCTUnwrap(ProactiveInsightSignalBridge.candidate(from: todo, nowMs: now + 10_000))

        XCTAssertEqual(first, later)
        XCTAssertEqual(first.windowEndMs, due)
        XCTAssertLessThanOrEqual(first.windowStartMs, now)
        XCTAssertNil(ProactiveInsightSignalBridge.candidate(from: todo, nowMs: due + 1))
    }

    func testEpisodeStoreSealedNotificationFeedsProactiveInsightSignalBridgeEndToEnd() async throws {
        let nc = NotificationCenter()
        let nowMs: Int64 = 1_765_100_000_000
        var uploadedBatches: [[ProactiveFollowupCandidate]] = []
        let bridge = ProactiveInsightSignalBridge(
            notificationCenter: nc,
            nowMs: { nowMs },
            uploader: { batch in
                uploadedBatches.append(batch)
                return ProactiveFollowupUploadResponse(accepted: batch.count, skipped: 0)
            }
        )
        bridge.startObserving()
        defer { bridge.stopObserving() }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("episode-proactive-seam-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let episodeStore = ChatEpisodeStore(baseDirectoryURL: tempDir)

        let normalEpisode = ChatEpisodeRecord(
            id: "ep_0007",
            conversationId: "conv-main-1234",
            ordinal: 7,
            afterMessageId: "m4",
            startSeq: 0,
            endSeq: 3,
            startMessageId: "m1",
            endMessageId: "m4",
            turnCount: 2,
            startedAtMillis: nowMs - 3_600_000,
            sealedAtMillis: nowMs,
            sealReason: .crossDay,
            title: "周五复查血压安排",
            summary: "约定周五上午去门诊复查血压并带记录本",
            distillationStatus: .pending
        )
        episodeStore.postProactiveEpisodeSealedNotificationIfNeeded(
            episode: normalEpisode,
            isExecutionLine: false,
            notificationCenter: nc
        )

        for _ in 0..<20 where uploadedBatches.isEmpty {
            await Task.yield()
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(uploadedBatches.count, 1)
        let uploaded = try XCTUnwrap(uploadedBatches.first?.first)
        XCTAssertEqual(uploaded.kind, .openQuestion)
        XCTAssertEqual(uploaded.subject, "周五复查血压安排")
        XCTAssertEqual(uploaded.contextHint, "约定周五上午去门诊复查血压并带记录本")
        XCTAssertEqual(uploaded.sourceEpisodeId, "ep_0007")
        XCTAssertEqual(uploaded.windowStartMs, nowMs)
        XCTAssertEqual(uploaded.windowEndMs, nowMs + ChatEpisodeConstants.proactiveFollowupWindowMillis)

        // Execution lines and legacy backfill episodes must never emit proactive candidates.
        episodeStore.postProactiveEpisodeSealedNotificationIfNeeded(
            episode: normalEpisode,
            isExecutionLine: true,
            notificationCenter: nc
        )
        let legacyEpisode = ChatEpisodeRecord(
            id: "ep_0008",
            conversationId: "conv-main-1234",
            ordinal: 8,
            afterMessageId: "m99",
            startSeq: 0,
            endSeq: 99,
            startMessageId: "m0",
            endMessageId: "m99",
            turnCount: 50,
            startedAtMillis: nowMs - 86_400_000,
            sealedAtMillis: nowMs,
            sealReason: .legacyBackfill,
            title: "历史归档",
            summary: "旧消息归档",
            distillationStatus: .skippedShort
        )
        episodeStore.postProactiveEpisodeSealedNotificationIfNeeded(
            episode: legacyEpisode,
            isExecutionLine: false,
            notificationCenter: nc
        )
        await Task.yield()
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(uploadedBatches.count, 1)
    }
}
