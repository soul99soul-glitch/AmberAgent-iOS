import XCTest
import Combine
import SwiftUI
import CoreText
import Shared
@testable import SwiftStreamingMarkdown
@testable import iosApp

@MainActor
final class ChatMessageProjectionTests: ChatMessageProjectionTestCase {
    func testMixedTimelineKeepsLocalStreamAndDelegatedTurnsInSendOrderAcrossPages() throws {
        func time(_ hour: Int32) -> Kotlinx_datetimeLocalDateTime {
            Kotlinx_datetimeLocalDateTime(year: 2026, month: 11, day: 29, hour: hour, minute: 0, second: 0, nanosecond: 0)
        }
        func message(_ hour: Int32, _ role: MessageRole) -> UIMessage {
            UIMessage(id: KotlinUuid.companion.random(), role: role,
                parts: [UIMessagePart.Text(text: "local", metadata: nil)], annotations: [],
                createdAt: time(hour), finishedAt: nil, modelId: nil, usage: nil, translation: nil)
        }
        let messages = [message(9, .user), message(15, .user), message(15, .assistant)]
        let localIDs = messages.map { ChatMessageProjector.messageId(for: $0) }
        let store = MacGatewayStore(defaults: try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString)))
        let mac = MacGatewayConnection(gatewayId: "mac", name: "Mac", addrs: ["example.test"], port: 443,
                                       fingerprint: "fixture", deviceId: "phone")
        store.configureForTesting(role: .mac, connection: mac, client: MacGatewayClient(addrs: mac.addrs,
            port: mac.port, fingerprint: mac.fingerprint, token: "fixture"))
        for hour: Int32 in [10, 17] {
            let date = try XCTUnwrap(ChatContextSnapshot.date(from: time(hour)))
            var submission = MacGatewayCloudDialoguePersistedSubmission(gatewayId: "gw", deviceId: "phone", kind: .mainMessage,
                requestId: "r\(hour)", workItemId: nil, text: "remote", receipt: nil, lastError: nil,
                updatedAt: date, conversationId: "chat")
            submission.updatedAt = .distantFuture // A later receipt must not move an old turn.
            store.slot(for: hour == 17 ? .mac : .cloud).cloudDialogueSubmissions.insert(submission, at: 0)
        }
        store.cloudDialogueProgressByWorkItem["legacy"] = .init(workItemId: "legacy", topicId: "old",
            statusLine: "done", processEventCount: 0, lastEventSeq: 99, outcome: .completed, conversationId: "chat")
        // A timestamp-less turn with a real result still belongs at the beginning of complete history.
        XCTAssertFalse(store.allUnifiedDelegatedRuns(for: "chat").contains { $0.workItemId == "legacy" })
        store.cloudDialogueEvents = [.init(seq: 99, id: "old-result", kind: .taskResult, role: "assistant",
            text: "真实历史结果", topicId: "old", workItemId: "legacy", conversationId: "chat")]
        let rows = UnifiedDelegatedTimelineRow.make(runs: store.allUnifiedDelegatedRuns(for: "chat"), store: store,
            history: ScopedCloudDialogueHistory(), scope: nil, conversationId: "chat", animated: [])
        let legacy = "cloud-work:legacy", morning = "cloud-sub:r10", evening = "mac-sub:r17"

        func order(_ rows: [UnifiedDelegatedTimelineRow], start: Int = 0) -> [String] {
            let projection = NativeTimelineProjector.build(messages: messages, event: .assistantStreamDelta,
                isGenerationActive: true, streamedMessageIDs: [localIDs[2]], startIndex: start)
            let placement = NativeTimelineDelegatedPlacement(entries: projection.entries, sortedRows: rows,
                after: start > 0 ? ChatContextSnapshot.date(from: messages[start - 1].createdAt) : nil)
            var result = placement.leading.map(\.id)
            for chunk in NativeTimelineChunk.group(projection.entries) {
                let afterEntry = placement.rows(in: chunk)
                for entry in chunk.entries {
                    if let id = entry.messageId { result.append(id) }
                    if entry.kind == .bottomAnchor { result.append(ChatLayout.bottomAnchorID) }
                    result += (afterEntry[entry.id] ?? []).map(\.id)
                }
            }
            return result
        }
        XCTAssertEqual(order(rows), [legacy, localIDs[0], morning, localIDs[1], localIDs[2], evening, ChatLayout.bottomAnchorID])
        XCTAssertEqual(order(rows.filter { $0.id != evening }), [legacy, localIDs[0], morning, localIDs[1], localIDs[2], ChatLayout.bottomAnchorID])
        XCTAssertEqual(order(rows, start: 1), [morning, localIDs[1], localIDs[2], evening, ChatLayout.bottomAnchorID])
    }



    func testSQLitePageIncludesBoundaryAndLiveDelegationsWithoutLeakingHistory() throws {
        let message = UIMessage.companion.user(prompt: "last page")
        let entries = NativeTimelineProjector.build(messages: [message], event: .historyPrepended).entries
        let boundary = try XCTUnwrap(ChatContextSnapshot.date(from: message.createdAt))
        let older = boundary.addingTimeInterval(-10)
        let store = MacGatewayStore(defaults: try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString)))
        for (id, outcome) in [("running", nil), ("approval", MacGatewayCloudDialogueOutcome.blocked),
                              ("uncertain", .completed), ("empty", .cancelled)] {
            store.cloudDialogueProgressByWorkItem[id] = .init(workItemId: id, topicId: id, statusLine: "status",
                processEventCount: 1, lastEventSeq: 1, outcome: outcome, isOutcomeUnknown: id == "uncertain", conversationId: "chat")
        }
        // A persisted running badge is not proof of a live request. Model actual in-flight
        // submissions and a pending approval before simulating missing timestamps.
        for id in ["running", "uncertain"] {
            store.cloudDialogueSubmissions.append(.init(gatewayId: "g", deviceId: "d", kind: .mainMessage,
                requestId: id, workItemId: id, text: "请求", receipt: nil, lastError: nil, updatedAt: Date(), conversationId: "chat"))
            if id == "running" { store.busyCloudDialogueRequestIds.insert(id) }
        }
        let approval = MacGatewayApprovalCardItem(sessionKey: "s", toolCallId: "tool", tool: "search_web",
            summary: "确认", targetDeviceName: "云端", workItemId: "approval", conversationId: "chat")
        let active = store.unifiedMacDelegatedRuns(for: "chat", approvals: [approval])
        XCTAssertEqual(Set(active.map(\.id)), ["cloud-work:running", "cloud-work:approval", "cloud-work:uncertain"])
        func event(_ id: String, _ date: Date?) -> UnifiedDelegatedTimelineRow {
            .event(.init(seq: 2, id: id, kind: .assistantReply, role: "assistant",
                         text: "reply", topicId: id, conversationId: "chat"), date)
        }
        let undated = event("undated", nil), history = event("old", older)
        let same = event("same", boundary), later = event("later", boundary.addingTimeInterval(1))
        let undatedTurns = active.map { run -> UnifiedDelegatedTimelineRow in
            var pending = run
            pending.timelineDate = nil
            return .turn(pending, attached: [], animate: false)
        }
        let live = undatedTurns.filter { $0.id != "cloud-work:uncertain" }
        XCTAssertEqual(live.count, 2)
        var stale = try XCTUnwrap(active.first { $0.badge == .running })
        stale.isBusy = false
        stale.timelineDate = nil
        let orphan = UnifiedDelegatedTimelineRow.turn(stale, attached: [], animate: false)
        stale.timelineDate = older
        let dated = UnifiedDelegatedTimelineRow.turn(stale, attached: [], animate: false)
        let rows = [undated, orphan] + undatedTurns + [history, same, later]
        let oldPage = NativeTimelineDelegatedPlacement(entries: entries, sortedRows: [dated], after: nil, startingAt: boundary)
        XCTAssertTrue(oldPage.leading.isEmpty && oldPage.afterEntry.isEmpty)
        XCTAssertEqual(NativeTimelineDelegatedPlacement(entries: entries, sortedRows: [dated], after: nil, startingAt: older).leading, [dated])
        var awaiting = try XCTUnwrap(active.first { $0.pendingApproval != nil })
        awaiting.timelineDate = older
        let oldApproval = UnifiedDelegatedTimelineRow.turn(awaiting, attached: [], animate: false)
        let hidden = NativeTimelineDelegatedPlacement(entries: entries, sortedRows: [oldApproval], after: nil, startingAt: boundary)
        XCTAssertTrue(hidden.leading.isEmpty && hidden.afterEntry.isEmpty)
        XCTAssertEqual(UnifiedDelegatedTimelineProjection.standaloneApprovals([approval], excluding: hidden.approvalIDs), [approval])
        let revealed = NativeTimelineDelegatedPlacement(entries: entries, sortedRows: [oldApproval], after: nil, startingAt: older)
        XCTAssertEqual(revealed.leading, [oldApproval])
        XCTAssertTrue(UnifiedDelegatedTimelineProjection.standaloneApprovals([approval], excluding: revealed.approvalIDs).isEmpty)
        let page = NativeTimelineDelegatedPlacement(entries: entries, sortedRows: rows, after: nil, startingAt: boundary)
        XCTAssertEqual(page.leading, live + [same])
        XCTAssertEqual(page.afterEntry.values.flatMap { $0 }, [later])
        let expanded = NativeTimelineDelegatedPlacement(entries: entries, sortedRows: rows, after: nil, startingAt: older)
        XCTAssertEqual(expanded.leading, live + [history, same])
        XCTAssertEqual(NativeTimelineDelegatedPlacement(entries: entries, sortedRows: rows, after: older).leading, live + [same])
    }

    func testDelegatedRepliesPreferVisibleTextAndStillSettleEmptyDirectReplies() throws {
        let store = MacGatewayStore(defaults: try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString)))
        let raw = #"< | DSML | calls>< | DSML | invoke name=""></ | DSML | invoke></ | DSML | calls>"#
        func reply(_ seq: Int64, _ topic: String, _ text: String) -> MacGatewayCloudDialogueEvent {
            MacGatewayStore.cloudDialogueDisplayEvent(.init(seq: seq, id: "reply-\(seq)",
                kind: topic == "work" ? .taskResult : .assistantReply, role: "assistant", text: text,
                topicId: topic, workItemId: topic == "work" ? "work" : nil, outcome: .completed, conversationId: "chat"))
        }
        store.cloudDialogueProgressByWorkItem["work"] = .init(workItemId: "work", topicId: "work",
            statusLine: "done", processEventCount: 1, lastEventSeq: 2, outcome: .completed, conversationId: "chat")
        for topic in ["direct", "empty"] {
            let receipt = MacGatewayCloudDialogueReceipt(eventId: "input-\(topic)", requestId: topic,
                topicId: topic, workItemIds: [], state: .received, replayed: false, soulRevision: nil)
            store.cloudDialogueSubmissions.append(.init(gatewayId: "cloud", deviceId: "phone",
                kind: .mainMessage, requestId: topic, workItemId: nil, text: "提问", receipt: receipt,
                lastError: nil, updatedAt: Date(), conversationId: "chat"))
        }
        store.cloudDialogueEvents = [reply(1, "work", "任务结果"), reply(2, "work", raw),
            reply(3, "direct", "直接回复"), reply(4, "direct", raw), reply(5, "empty", raw)]
        let runs = store.unifiedMacDelegatedRuns(for: "chat")
        XCTAssertEqual(runs.first { $0.workItemId == "work" }?.resultText, "任务结果")
        XCTAssertEqual(runs.first { $0.requestId == "direct" }?.resultText, "直接回复")
        let empty = try XCTUnwrap(runs.first { $0.requestId == "empty" })
        XCTAssertEqual(empty.badge, .completed)
        XCTAssertEqual(empty.statusLine, MacGatewayCloudDialogueOutcome.completed.displayTitle)
        XCTAssertFalse(empty.statusLine.isEmpty)
    }

    func testNonTailConcurrentTaskKeepsLiveRenderingAndReleasesItOnCompletion() throws {
        let a = UIMessage.companion.assistant(prompt: "A partial")
        let b = UIMessage.companion.assistant(prompt: "B partial")
        let messages = [UIMessage.companion.user(prompt: "A"), a,
                        UIMessage.companion.user(prompt: "B"), b]
        let idA = ChatMessageProjector.messageId(for: a)
        let idB = ChatMessageProjector.messageId(for: b)
        let cache = NativeTimelineProjectionCache()
        let store = ChatRenderStateStore()
        func project(live: Set<String>) -> NativeTimelineProjection {
            cache.projection(messages: messages, event: .assistantStreamDelta, sourceRevision: 1,
                startIndex: 0, configurationIssue: nil, isGenerationActive: true, isLoading: true,
                isRecognizingImages: false, contextCompactState: .idle, contextCompactBoundaries: [],
                viewportState: ChatViewportState(), displaySettingSignature: 0, generativeUiSettingSignature: 0,
                renderStateRevision: 0, reasoningLevelLabel: nil, streamedMessageIDs: [idA, idB],
                liveTaskTailIDs: live, renderStateStore: store, variantInfoProvider: { _ in nil },
                contentHashProvider: { _, _ in 0 })
        }
        let active = project(live: [idA, idB])
        let first = try XCTUnwrap(active.messageEntry(for: idA))
        XCTAssertFalse(first.isLastMessage)
        XCTAssertTrue(first.isTaskLive)
        XCTAssertTrue(first.liveMarkdownRenderingEnabled)
        let afterACompletes = project(live: [idB])
        let finished = try XCTUnwrap(afterACompletes.messageEntry(for: idA))
        XCTAssertFalse(finished.isTaskLive)
        XCTAssertFalse(finished.liveMarkdownRenderingEnabled)
        XCTAssertTrue(try XCTUnwrap(afterACompletes.messageEntry(for: idB)).isTaskLive)
    }

    func testToolProjectionReusesHistoryAndRefreshesNonTailBackfills() throws {
        let cache = NativeTimelineProjectionCache()
        let hashes = ChatRowContentHashCache()
        let renderStore = ChatRenderStateStore()
        var messages = (0..<60).map { UIMessage.companion.assistant(prompt: "历史 \($0)") }
        var revision = 0
        var requested: [Int] = []
        let streamed = Set([ChatMessageProjector.messageId(for: messages.last!)])
        var boundary = ChatContextCompactBoundary(id: "tools-compact",
            afterMessageId: ChatMessageProjector.messageId(for: messages[20]),
            coveredMessageIds: [ChatMessageProjector.messageId(for: messages[0])],
            state: ChatContextCompactState(status: .completed, summary: "摘要", updatedAt: Date()))
        func project(_ event: ChatEvent, display: String = "") -> NativeTimelineProjection {
            revision += 1
            requested = []
            return cache.projection(messages: messages, event: event, sourceRevision: revision,
                startIndex: 0, configurationIssue: nil, isGenerationActive: true,
                isLoading: false, isRecognizingImages: false, contextCompactState: .idle,
                contextCompactBoundaries: [boundary], viewportState: ChatViewportState(),
                displaySettingSignature: display.isEmpty ? 0 : display.hashValue, generativeUiSettingSignature: 0,
                renderStateRevision: 0, reasoningLevelLabel: nil, streamedMessageIDs: streamed,
                renderStateStore: renderStore, variantInfoProvider: { index in
                    requested.append(index); return nil
                }, contentHashProvider: { row, streaming in
                    streaming ? hashes.streamingTailLayoutToken(for: row) : hashes.contentHash(for: row)
                })
        }
        let before = project(.toolResultAppended)
        XCTAssertEqual(requested.count, 60)
        let old = messages[40]
        let output = UIMessagePart.Text(text: #"{"status":"completed","stdout":"late"}"#, metadata: nil)
        let tool = UIMessagePart.Tool(toolCallId: "late-ssh", toolName: "terminal_execute", input: "{}",
            output: [output], approvalState: ToolApprovalState.Auto.shared, streamIndex: nil, metadata: nil)
        messages[40] = UIMessage(id: old.id, role: old.role, parts: [tool], annotations: [],
            createdAt: old.createdAt, finishedAt: old.finishedAt, modelId: nil, usage: nil, translation: nil)
        let after = project(.toolResultAppended)
        XCTAssertEqual(requested, [40, 59], "只重建变化的历史行与承载运行状态的尾行")
        let full = NativeTimelineProjector.build(messages: messages, event: .toolResultAppended,
            isGenerationActive: true, contextCompactBoundaries: [boundary],
            streamedMessageIDs: streamed, renderStateStore: renderStore,
            contentHashProvider: { row, streaming in
                streaming ? hashes.streamingTailLayoutToken(for: row) : hashes.contentHash(for: row)
            })
        XCTAssertEqual(after, full, "增量结果必须与全量投影完全一致，包括压缩标记与行操作索引")
        XCTAssertEqual(before.entries.first, after.entries.first)
        output.metadata = [:]
        _ = project(.toolResultAppended)
        XCTAssertEqual(requested, [40, 59], "同一消息对象内的 metadata 修改不能被 identity 短路")
        boundary = ChatContextCompactBoundary(id: boundary.id, afterMessageId: boundary.afterMessageId,
            coveredMessageIds: boundary.coveredMessageIds,
            state: ChatContextCompactState(status: .completed, summary: "更新后的摘要", updatedAt: Date()))
        let newBoundary = project(.toolResultAppended)
        XCTAssertEqual(requested.count, 60, "同 id 压缩边界内容变化必须使结构缓存失效")
        XCTAssertEqual(newBoundary.entries.first { $0.kind == .contextMarker }?.compactState?.summary, "更新后的摘要")
        _ = project(.toolResultAppended, display: "changed-font")
        XCTAssertEqual(requested.count, 60, "显示设置变化必须全量重建")
        messages.insert(UIMessage.companion.user(prompt: "新输入"), at: 0)
        _ = project(.toolResultAppended)
        XCTAssertEqual(requested.count, 61, "消息结构变化必须重新计算全部操作索引")
        cache.reset()
        _ = project(.conversationSwitched)
        XCTAssertEqual(requested.count, 61, "切换会话不得复用旧快照")
        let backfilled = messages[20]
        messages[20] = UIMessage(id: backfilled.id, role: backfilled.role, parts: [tool],
            annotations: [], createdAt: backfilled.createdAt, finishedAt: backfilled.finishedAt,
            modelId: nil, usage: nil, translation: nil)
        let tail = messages.last!
        messages[messages.count - 1] = UIMessage(id: tail.id, role: tail.role,
            parts: [UIMessagePart.Text(text: "回填后继续流式输出", metadata: nil)],
            annotations: [], createdAt: tail.createdAt, finishedAt: nil,
            modelId: nil, usage: nil, translation: nil)
        let coalesced = project(.assistantStreamDelta)
        XCTAssertEqual(requested.count, 61, "历史回填与尾行 delta 合并时必须退出仅尾行快路径")
        XCTAssertTrue(coalesced.messageEntry(for: ChatMessageProjector.messageId(for: backfilled))?.message === messages[20])
        let hidden = IosMailboxMessageBridge.shared.makeMessage(
            authorThreadId: "/root/reviewer", type: "MESSAGE", payload: "内部进展")
        messages.insert(hidden, at: 40)
        let withHiddenMessage = project(.toolResultAppended)
        XCTAssertNil(withHiddenMessage.messageEntry(for: ChatMessageProjector.messageId(for: hidden)))
        (hidden.parts[0] as! UIMessagePart.Text).metadata = nil
        let withVisibleMessage = project(.toolResultAppended)
        XCTAssertNotNil(withVisibleMessage.messageEntry(for: ChatMessageProjector.messageId(for: hidden)),
            "metadata 改变可见性时，不能因 UIMessage 身份未变而漏掉新行")
        XCTAssertEqual(requested.count, 62)
    }

    func testHistoryWindowPreservesAbsoluteIndicesCompactionAndStreamingTail() throws {
        let messages = (0..<451).map { UIMessage.companion.assistant(prompt: "历史消息 \($0)") }
        let boundary = ChatContextCompactBoundary(
            id: "window-compact",
            afterMessageId: ChatMessageProjector.messageId(for: messages[420]),
            coveredMessageIds: [ChatMessageProjector.messageId(for: messages[0])],
            state: ChatContextCompactState(status: .completed, summary: "历史摘要", updatedAt: Date())
        )
        var projectedIndices: [Int] = []
        let initial = NativeTimelineProjector.build(
            messages: messages,
            event: .assistantStreamDelta,
            contextCompactBoundaries: [boundary],
            variantInfoProvider: { index in
                projectedIndices.append(index)
                return nil
            },
            startIndex: 391
        )
        XCTAssertEqual(projectedIndices, Array(391..<451), "首屏只为窗口内消息生成行模型，仍使用原始索引")
        let first = try XCTUnwrap(initial.entries.first { $0.kind == .message })
        XCTAssertEqual(first.index, 391)
        XCTAssertTrue(first.isAssistantContinuation)
        XCTAssertTrue(first.isCompactedHistory, "压缩范围必须包含窗口外的已覆盖消息")
        XCTAssertTrue(initial.entries.contains { $0.id == "context-compact-window-compact" })
        let tail = try XCTUnwrap(initial.entries.last { $0.kind == .message })
        XCTAssertEqual(tail.index, 450)
        XCTAssertTrue(tail.isLastMessage)
        XCTAssertTrue(tail.isStreaming)
        XCTAssertFalse(tail.isCompactedHistory)
        XCTAssertEqual(initial.entries.last?.id, ChatLayout.bottomAnchorID)

        let expanded = NativeTimelineProjector.build(
            messages: messages, event: .assistantStreamDelta,
            contextCompactBoundaries: [boundary], startIndex: 331
        )
        XCTAssertEqual(expanded.entries.filter { $0.kind == .message }.count, 120)
        XCTAssertEqual(Array(expanded.entries.suffix(initial.entries.count)), initial.entries,
                       "加载更早消息不改变已显示消息的身份、索引和尾部锚点")
    }

    func testLiveTailModelPublishesAtMostOncePerSignalRevision() {
        let message = UIMessage(
            id: KotlinUuid.companion.random(),
            role: MessageRole.assistant,
            parts: [UIMessagePart.Text(text: "stream", metadata: nil)],
            annotations: [],
            createdAt: chatNowLocalDateTime(),
            finishedAt: nil,
            modelId: nil,
            usage: nil,
            translation: nil
        )
        let renderState = ChatRenderState(
            rendererMode: .streamingMarkdown,
            hasEverStreamed: true,
            liveRenderingEnabled: true,
            frozenMarkdownSnapshot: nil
        )
        let model = ChatLiveTailModel(
            message: message,
            isGenerationActive: true,
            renderState: renderState
        )
        var publishedUpdates = 0
        let cancellable = model.objectWillChange.sink { publishedUpdates += 1 }

        model.update(
            message: message,
            isGenerationActive: true,
            renderState: renderState,
            sourceRevision: 7
        )
        model.update(
            message: message,
            isGenerationActive: true,
            renderState: renderState,
            sourceRevision: 7
        )
        XCTAssertEqual(publishedUpdates, 1)

        model.update(
            message: message,
            isGenerationActive: true,
            renderState: renderState,
            sourceRevision: 8
        )
        XCTAssertEqual(publishedUpdates, 2)
        withExtendedLifetime(cancellable) {}
    }

    func testInitialLoadRowsDoNotAnimateInsertion() {
        let rows = ChatMessageProjector.rows(
            messages: [
                UIMessage.companion.user(prompt: "你好"),
                UIMessage.companion.assistant(prompt: "在。")
            ],
            event: .conversationLoaded
        )

        XCTAssertEqual(rows.count, 2)
        XCTAssertFalse(rows[0].canAnimateInsertion)
        XCTAssertFalse(rows[1].canAnimateInsertion)
    }

    func testOnlyLastUserAppendCanAnimateInsertion() {
        let user = UIMessage.companion.user(prompt: "新的问题")
        let rows = ChatMessageProjector.rows(
            messages: [user],
            event: .userMessageAppended
        )

        XCTAssertEqual(rows.first?.messageId, ChatMessageProjector.messageId(for: user))
        XCTAssertTrue(rows.first?.canAnimateInsertion ?? false)
    }

    func testBranchChangeDoesNotAnimateUserRows() {
        let rows = ChatMessageProjector.rows(
            messages: [UIMessage.companion.user(prompt: "切分支后的用户消息")],
            event: .branchChanged
        )

        XCTAssertFalse(rows.first?.canAnimateInsertion ?? true)
    }

    func testStreamingFinalReplaceKeepsRowIdentityAndStreamedMemory() {
        let streamed = UIMessage.companion.assistant(prompt: "正在生成")
        let messageId = ChatMessageProjector.messageId(for: streamed)

        let streamingRows = ChatMessageProjector.rows(
            messages: [streamed],
            event: .assistantStreamDelta
        )
        let finalRows = ChatMessageProjector.rows(
            messages: [streamed],
            event: .generationCompleted,
            streamedMessageIDs: [messageId]
        )

        XCTAssertEqual(streamingRows.first?.rowId, finalRows.first?.rowId)
        XCTAssertTrue(streamingRows.first?.isStreaming ?? false)
        XCTAssertTrue(finalRows.first?.hasEverStreamed ?? false)
    }

    func testTimelinePlanAlwaysEndsWithStableBottomAnchor() {
        let plan = ChatTimelinePlanner.build(
            messages: [UIMessage.companion.user(prompt: "你好")],
            event: .userMessageAppended
        )

        XCTAssertEqual(plan.entries.last, .bottomAnchor(id: ChatTimelinePlanner.bottomAnchorID))
    }

    func testTimelinePlanKeepsStreamingRendererAfterGenerationCompletes() {
        let assistant = UIMessage.companion.assistant(prompt: "# 标题\n\n正在生成长内容")
        let messageId = ChatMessageProjector.messageId(for: assistant)

        let streamingPlan = ChatTimelinePlanner.build(
            messages: [assistant],
            event: .assistantStreamDelta
        )
        let completedPlan = ChatTimelinePlanner.build(
            messages: [assistant],
            event: .generationCompleted,
            streamedMessageIDs: [messageId]
        )

        XCTAssertEqual(streamingPlan.messageEntry(for: messageId)?.id, completedPlan.messageEntry(for: messageId)?.id)
        XCTAssertEqual(streamingPlan.messageEntry(for: messageId)?.renderer, .streamingAssistantMarkdown)
        XCTAssertEqual(completedPlan.messageEntry(for: messageId)?.renderer, .streamingAssistantMarkdown)
        XCTAssertFalse(completedPlan.messageEntry(for: messageId)?.isStreaming ?? true)
        XCTAssertTrue(completedPlan.messageEntry(for: messageId)?.hasEverStreamed ?? false)
    }

    func testTimelinePlanUsesStaticRendererForHistoricalAssistantWithoutStreamMemory() {
        let assistant = UIMessage.companion.assistant(prompt: "历史回复")
        let messageId = ChatMessageProjector.messageId(for: assistant)

        let plan = ChatTimelinePlanner.build(
            messages: [assistant],
            event: .conversationLoaded
        )

        XCTAssertEqual(plan.messageEntry(for: messageId)?.renderer, .staticAssistantMarkdown)
    }

    func testTimelineRenderTokenChangesWhenStreamingTextChanges() {
        let short = UIMessage.companion.assistant(prompt: "第一段")
        let longer = UIMessage.companion.assistant(prompt: "第一段，继续追加新的 token")

        let shortPlan = ChatTimelinePlanner.build(messages: [short], event: .assistantStreamDelta)
        let longerPlan = ChatTimelinePlanner.build(messages: [longer], event: .assistantStreamDelta)

        XCTAssertNotEqual(shortPlan.latestRenderToken, longerPlan.latestRenderToken)
    }

    func testMessageIdKeepsDescriptionFormatViaCheapAccessor() {
        // messageId 改用 toHexDashString() 直接访问器;app 内另有少量
        // String(describing: message.id) 站点(MessageBubbleView 身份串、
        // context compaction),两种写法必须逐字等价,否则 ForEach 身份会串线。
        let message = UIMessage.companion.assistant(prompt: "格式 canary")

        XCTAssertEqual(message.id.toHexDashString(), String(describing: message.id))
        XCTAssertEqual(ChatMessageProjector.messageId(for: message), String(describing: message.id))
    }

    func testTimelinePlanCanSkipRenderTokensForNonNativePaths() {
        let assistant = UIMessage.companion.assistant(prompt: "正在生成")

        let skipped = ChatTimelinePlanner.build(
            messages: [assistant],
            event: .assistantStreamDelta,
            includeRenderTokens: false
        )
        let skippedEntries = skipped.entries.compactMap { entry -> ChatTimelineMessageEntry? in
            guard case let .message(messageEntry) = entry else { return nil }
            return messageEntry
        }
        XCTAssertFalse(skippedEntries.isEmpty)
        XCTAssertTrue(skippedEntries.allSatisfy { $0.renderToken.isEmpty })
        XCTAssertTrue(skipped.latestRenderToken.isEmpty)

        // 默认路径(native mirror diff 消费 token)必须保留非空 token。
        let withTokens = ChatTimelinePlanner.build(
            messages: [assistant],
            event: .assistantStreamDelta
        )
        let tokenEntries = withTokens.entries.compactMap { entry -> ChatTimelineMessageEntry? in
            guard case let .message(messageEntry) = entry else { return nil }
            return messageEntry
        }
        XCTAssertTrue(tokenEntries.allSatisfy { !$0.renderToken.isEmpty })
        XCTAssertFalse(withTokens.latestRenderToken.isEmpty)
    }

    func testToolRoundsShareAssistantHeaderUntilNextUserMessage() throws {
        let user = UIMessage.companion.user(prompt: "查一下资料")
        let toolRound = UIMessage(
            id: KotlinUuid.companion.random(),
            role: MessageRole.assistant,
            parts: [UIMessagePart.Tool(
                toolCallId: "search-1",
                toolName: "search_web",
                input: "{}",
                output: [UIMessagePart.Text(text: "检索结果", metadata: nil)],
                approvalState: ToolApprovalState.Auto.shared,
                streamIndex: nil,
                metadata: nil
            )],
            annotations: [],
            createdAt: chatNowLocalDateTime(),
            finishedAt: chatNowLocalDateTime(),
            modelId: nil,
            usage: nil,
            translation: nil
        )
        let answer = UIMessage.companion.assistant(prompt: "根据检索结果回答")
        // A hidden tool-only row has no header to continue. Once a visible answer owns the
        // header, intervening hidden tools must preserve that ownership.
        let hidden = NativeTimelineProjector.build(messages: [user, toolRound, answer], event: .conversationLoaded)
        XCTAssertTrue(try XCTUnwrap(hidden.messageEntry(for: toolRound.id.toHexDashString())).isGlobalStatusOnly)
        XCTAssertFalse(try XCTUnwrap(hidden.messageEntry(for: answer.id.toHexDashString())).isAssistantContinuation)
        let first = UIMessage.companion.assistant(prompt: "先确认一下来源。")
        let messages = [user, first, toolRound, answer]
        let loaded = NativeTimelineProjector.build(messages: messages, event: .conversationLoaded)
        XCTAssertEqual(loaded.entries.filter { $0.kind == .message }.map(\.isAssistantContinuation),
                       [false, false, true, true])
        XCTAssertEqual(loaded.entries.compactMap(\.messageId), messages.map(ChatMessageProjector.messageId(for:)))

        let streaming = try XCTUnwrap(NativeTimelineProjector.replacingStreamingTail(
            in: loaded,
            messages: messages,
            event: .assistantStreamDelta,
            isGenerationActive: true,
            viewportState: ChatViewportState()
        ))
        XCTAssertTrue(try XCTUnwrap(streaming.entries.last { $0.kind == .message }).isAssistantContinuation)

        let nextTurn = messages + [UIMessage.companion.user(prompt: "继续解释"),
                                   UIMessage.companion.assistant(prompt: "新的回复")]
        let plan = ChatTimelinePlanner.build(messages: nextTurn, event: .conversationLoaded)
        XCTAssertEqual(plan.entries.compactMap { entry -> Bool? in
            guard case let .message(message) = entry else { return nil }
            return message.rowModel.isAssistantContinuation
        }, [false, false, true, true, false, false])

        let afterDeletion = NativeTimelineProjector.build(messages: [user, answer], event: .branchChanged)
        XCTAssertFalse(try XCTUnwrap(afterDeletion.entries.last { $0.kind == .message }).isAssistantContinuation)
    }

    func testNativeTimelineProjectionMirrorsTimelinePlanIdentityAndDecorations() {
        let user = UIMessage.companion.user(prompt: "问题")
        let assistant = UIMessage.companion.assistant(prompt: "回答")
        let plan = ChatTimelinePlanner.build(
            messages: [user, assistant],
            event: .assistantStreamDelta,
            includePendingAssistant: true
        )
        let projection = NativeTimelineProjector.build(
            messages: [user, assistant],
            event: .assistantStreamDelta,
            includePendingAssistant: true
        )

        XCTAssertEqual(projection.latestRenderToken, plan.latestRenderToken)
        XCTAssertEqual(projection.entries.map(\.id), plan.entries.map(\.id))
        XCTAssertEqual(projection.entries.map(\.kind), [
            .message,
            .message,
            .pendingAssistant,
            .bottomAnchor
        ])
        XCTAssertEqual(projection.entries.last?.id, ChatTimelinePlanner.bottomAnchorID)
    }

    func testNativeTimelineProjectionIncludesEmptyAndConfigurationDecorations() {
        let emptyProjection = NativeTimelineProjector.build(
            messages: [],
            event: .conversationLoaded
        )
        let configurationProjection = NativeTimelineProjector.build(
            messages: [],
            event: .conversationLoaded,
            configurationIssue: .missingAPIKey
        )

        XCTAssertEqual(emptyProjection.entries.map(\.kind), [.emptyState, .bottomAnchor])
        XCTAssertEqual(configurationProjection.entries.map(\.kind), [
            .configurationIssue(compact: false),
            .bottomAnchor
        ])
    }

    func testNativeTimelineProjectionIncludesTailDecorationsBeforeBottomAnchor() {
        let context = ChatContextCompactState(
            status: .compacting,
            summary: "已压缩上下文",
            updatedAt: Date(timeIntervalSince1970: 1)
        )
        let projection = NativeTimelineProjector.build(
            messages: [UIMessage.companion.assistant(prompt: "回答")],
            event: .conversationLoaded,
            isRecognizingImages: true,
            contextCompactState: context
        )

        XCTAssertEqual(projection.entries.map(\.kind), [
            .message,
            .visionRecognition,
            .contextMarker,
            .bottomAnchor
        ])
    }

    func testCompactBoundaryStaysWithCoveredHistoryWhenConversationContinues() throws {
        let old = UIMessage.companion.user(prompt: "old history")
        let recent = UIMessage.companion.assistant(prompt: "recent answer")
        let new = UIMessage.companion.user(prompt: "continue")
        let oldID = String(describing: old.id)
        let boundary = ChatContextCompactBoundary(
            id: "compact-1", afterMessageId: String(describing: recent.id), coveredMessageIds: [oldID],
            state: ChatContextCompactState(status: .completed, summary: "summary", updatedAt: Date())
        )
        for messages in [[old, recent], [old, recent, new]] {
            let projection = NativeTimelineProjector.build(
                messages: messages, event: .conversationLoaded, contextCompactBoundaries: [boundary]
            )
            XCTAssertEqual(projection.entries[2].id, "context-compact-compact-1")
            XCTAssertEqual(projection.entries[2].compactState?.status, .completed)
            XCTAssertTrue(try XCTUnwrap(projection.messageEntry(for: oldID)).isCompactedHistory)
            XCTAssertTrue(try XCTUnwrap(projection.messageEntry(for: String(describing: recent.id))).isCompactedHistory)
            XCTAssertFalse(projection.messageEntry(for: String(describing: new.id))?.isCompactedHistory ?? false)
            XCTAssertEqual(projection.entries.filter { $0.kind == .contextMarker }.count, 1)
        }
        let switched = NativeTimelineProjector.build(
            messages: [recent, new], event: .branchChanged, contextCompactBoundaries: [boundary]
        )
        XCTAssertFalse(switched.entries.contains { $0.kind == .contextMarker || $0.isCompactedHistory })
    }

    func testNativeTimelineProjectionLeavesWaitingStatusToTopIslandByDefault() {
        let user = UIMessage.companion.user(prompt: "问题")
        let assistant = UIMessage.companion.assistant(prompt: "回答")

        let loadingAfterUser = NativeTimelineProjector.build(
            messages: [user],
            event: .userMessageAppended,
            isLoading: true
        )
        let explicitPendingAfterUser = NativeTimelineProjector.build(
            messages: [user],
            event: .userMessageAppended,
            isLoading: true,
            includePendingAssistant: true
        )
        let generatingAfterAssistant = NativeTimelineProjector.build(
            messages: [assistant],
            event: .assistantStreamDelta,
            isGenerationActive: true
        )

        XCTAssertEqual(loadingAfterUser.entries.map(\.kind), [.message, .bottomAnchor])
        XCTAssertEqual(
            explicitPendingAfterUser.entries.map(\.kind),
            [.message, .pendingAssistant, .bottomAnchor]
        )
        XCTAssertEqual(generatingAfterAssistant.entries.map(\.kind), [.message, .bottomAnchor])
    }

    func testNativeTimelineProjectionPreservesStreamingRendererMemory() {
        let assistant = UIMessage.companion.assistant(prompt: "流式内容")
        let messageId = ChatMessageProjector.messageId(for: assistant)

        let completedProjection = NativeTimelineProjector.build(
            messages: [assistant],
            event: .generationCompleted,
            streamedMessageIDs: [messageId]
        )
        let entry = completedProjection.messageEntry(for: messageId)

        XCTAssertEqual(entry?.kind, .message)
        XCTAssertEqual(entry?.messageId, messageId)
        XCTAssertEqual(entry?.renderer, .streamingAssistantMarkdown)
        XCTAssertFalse(entry?.isStreaming ?? true)
        XCTAssertTrue(entry?.hasEverStreamed ?? false)
    }

    func testNativeTimelineRendererMatrixMatchesTimelinePlanner() {
        let historical = UIMessage.companion.assistant(prompt: "历史回复")
        let streaming = UIMessage.companion.assistant(prompt: "正在生成")
        let completed = UIMessage.companion.assistant(prompt: "刚刚完成")
        let completedId = ChatMessageProjector.messageId(for: completed)
        let cases: [(message: UIMessage, event: ChatEvent, streamedIDs: Set<String>)] = [
            (historical, .conversationLoaded, []),
            (streaming, .assistantStreamDelta, []),
            (completed, .generationCompleted, [completedId])
        ]

        for item in cases {
            let messageId = ChatMessageProjector.messageId(for: item.message)
            let plan = ChatTimelinePlanner.build(
                messages: [item.message],
                event: item.event,
                streamedMessageIDs: item.streamedIDs
            )
            let projection = NativeTimelineProjector.build(
                messages: [item.message],
                event: item.event,
                streamedMessageIDs: item.streamedIDs
            )

            XCTAssertEqual(
                projection.messageEntry(for: messageId)?.renderer,
                plan.messageEntry(for: messageId)?.renderer
            )
            XCTAssertEqual(
                projection.messageEntry(for: messageId)?.hasEverStreamed,
                plan.messageEntry(for: messageId)?.hasEverStreamed
            )
            XCTAssertEqual(
                projection.messageEntry(for: messageId)?.isStreaming,
                plan.messageEntry(for: messageId)?.isStreaming
            )
        }
    }

    func testNativeTimelineProjectionCarriesActiveStreamingTailRendererIdentity() {
        let user = UIMessage.companion.user(prompt: "问题")
        let assistant = UIMessage.companion.assistant(prompt: "正在流式")
        let messageId = ChatMessageProjector.messageId(for: assistant)

        let projection = NativeTimelineProjector.build(
            messages: [user, assistant],
            event: .assistantStreamDelta,
            isGenerationActive: true,
            streamedMessageIDs: [messageId]
        )
        let entry = projection.messageEntry(for: messageId)

        XCTAssertEqual(entry?.renderer, .streamingAssistantMarkdown)
        XCTAssertTrue(entry?.isStreaming ?? false)
        XCTAssertTrue(entry?.hasEverStreamed ?? false)
    }

    func testNativeTimelineProjectionCarriesFullVariantInfoAndRenderDigest() {
        let user = UIMessage.companion.user(prompt: "问题")
        let messageId = ChatMessageProjector.messageId(for: user)
        let projection = NativeTimelineProjector.build(
            messages: [user],
            event: .conversationLoaded,
            displaySettingSignature: "display".hashValue,
            generativeUiSettingSignature: "generative".hashValue,
            variantInfoProvider: { index in
                index == 0
                    ? IOSConversationStore.VariantInfo(variantCount: 3, selectedIndex: 1)
                    : nil
            },
            contentHashProvider: { _, _ in 42 }
        )
        let entry = projection.messageEntry(for: messageId)

        XCTAssertEqual(entry?.variantInfo, NativeTimelineVariantInfo(variantCount: 3, selectedIndex: 1))
        XCTAssertEqual(entry?.hasMultipleVariants, true)
        XCTAssertNotNil(entry?.renderDigest)
    }

    func testNativeStaticTimelineViewportPolicyPublishesBottomButtonAndLODState() {
        let shortContent = NativeStaticTimelineViewportPolicy.state(
            distanceToBottom: 0,
            visibleHeight: 800,
            contentHeight: 400,
            hasMessages: true
        )
        XCTAssertTrue(shortContent.isAtBottom)
        XCTAssertFalse(shortContent.isContentScrollable)
        XCTAssertFalse(shortContent.showScrollToBottom)
        XCTAssertFalse(shortContent.followPaused)
        XCTAssertFalse(shortContent.liveRenderingFarFromBottom)

        let awayFromBottom = NativeStaticTimelineViewportPolicy.state(
            distanceToBottom: 950,
            visibleHeight: 800,
            contentHeight: 2_200,
            hasMessages: true
        )
        XCTAssertFalse(awayFromBottom.isAtBottom)
        XCTAssertTrue(awayFromBottom.isContentScrollable)
        XCTAssertTrue(awayFromBottom.showScrollToBottom)
        XCTAssertFalse(awayFromBottom.followPaused)
        XCTAssertTrue(awayFromBottom.liveRenderingFarFromBottom)

        let userDraggingAwayFromBottom = NativeStaticTimelineViewportPolicy.state(
            distanceToBottom: 950,
            visibleHeight: 800,
            contentHeight: 2_200,
            hasMessages: true,
            userInteracting: true
        )
        XCTAssertTrue(userDraggingAwayFromBottom.followPaused)

        let driverPausedAfterDrag = NativeStaticTimelineViewportPolicy.state(
            distanceToBottom: 950,
            visibleHeight: 800,
            contentHeight: 2_200,
            hasMessages: true,
            driverPausedForUser: true
        )
        XCTAssertTrue(driverPausedAfterDrag.followPaused, "手指抬起后的几何帧不能清掉 native driver 持有的历史浏览暂停。")

        let bottomOfScrollableContent = NativeStaticTimelineViewportPolicy.state(
            distanceToBottom: 0,
            visibleHeight: 800,
            contentHeight: 2_200,
            hasMessages: true
        )
        XCTAssertTrue(bottomOfScrollableContent.isAtBottom)
        XCTAssertTrue(bottomOfScrollableContent.isContentScrollable)
        XCTAssertFalse(bottomOfScrollableContent.showScrollToBottom)
        XCTAssertFalse(bottomOfScrollableContent.followPaused)
        XCTAssertFalse(bottomOfScrollableContent.liveRenderingFarFromBottom)
    }

    func testNativeStaticTimelineRendererMemoryKeepsCompletedStreamingAssistant() {
        let user = UIMessage.companion.user(prompt: "问题")
        let assistant = UIMessage.companion.assistant(prompt: "回答")
        let assistantID = ChatMessageProjector.messageId(for: assistant)

        let remembered = NativeStaticTimelineRendererMemory.nextStreamedMessageIDs(
            previous: [],
            event: .generationCompleted,
            messages: [user, assistant]
        )

        XCTAssertEqual(remembered, Set([assistantID]))

        // A failure after a new trailing user message must not retroactively tag an older
        // historical assistant message as `hasEverStreamed`.
        let nextUser = UIMessage.companion.user(prompt: "下一轮问题")
        let afterFailedTurn = NativeStaticTimelineRendererMemory.nextStreamedMessageIDs(
            previous: [],
            event: .generationFailed,
            messages: [user, assistant, nextUser]
        )
        XCTAssertTrue(afterFailedTurn.isEmpty)

        // When an opening ack and a follow-up tool message arrive before the first streaming
        // frame renders, both assistant messages in the current turn are remembered while older
        // history before `nextUser` stays untouched.
        let ack = UIMessage.companion.assistant(prompt: "我去看一下。")
        let toolRound = UIMessage.companion.assistant(prompt: "工具结果")
        let ackID = ChatMessageProjector.messageId(for: ack)
        let toolRoundID = ChatMessageProjector.messageId(for: toolRound)
        let currentTurn = NativeStaticTimelineRendererMemory.nextStreamedMessageIDs(
            previous: [],
            event: .toolResultAppended,
            messages: [user, assistant, nextUser, ack, toolRound]
        )
        XCTAssertEqual(currentTurn, Set([ackID, toolRoundID]))
        XCTAssertFalse(currentTurn.contains(assistantID))
    }

    func testNativeTimelineKeepsLiveTailModelAcrossGenerationCompletion() throws {
        let assistant = UIMessage.companion.assistant(prompt: "流式回答")
        let messageID = ChatMessageProjector.messageId(for: assistant)
        let store = ChatRenderStateStore()
        let streamingRow = ChatMessageRowModel(
            rowId: messageID,
            messageId: messageID,
            message: assistant,
            role: MessageRole.assistant,
            parts: assistant.parts,
            index: 0,
            isLast: true,
            isStreaming: true,
            hasEverStreamed: true,
            canAnimateInsertion: false
        )
        let streamingState = store.stateForRow(
            streamingRow,
            isLiveRenderingFarFromBottom: false
        )
        let streamingModel = try XCTUnwrap(store.liveTailModel(
            for: streamingRow,
            renderState: streamingState,
            isGenerationActive: true
        ))
        let completedRow = ChatMessageRowModel(
            rowId: messageID,
            messageId: messageID,
            message: assistant,
            role: MessageRole.assistant,
            parts: assistant.parts,
            index: 0,
            isLast: true,
            isStreaming: false,
            hasEverStreamed: true,
            canAnimateInsertion: false
        )
        let completedState = store.stateForRow(
            completedRow,
            isLiveRenderingFarFromBottom: false
        )

        let completedModel = store.liveTailModel(
            for: completedRow,
            renderState: completedState,
            isGenerationActive: false
        )

        XCTAssertNotNil(completedModel)
        XCTAssertTrue(streamingModel === completedModel)
    }

    func testNativeStaticTimelineRendererMemoryResetsOnConversationBoundary() {
        let assistant = UIMessage.companion.assistant(prompt: "回答")
        let assistantID = ChatMessageProjector.messageId(for: assistant)

        let reset = NativeStaticTimelineRendererMemory.nextStreamedMessageIDs(
            previous: [assistantID],
            event: .conversationLoaded,
            messages: [assistant]
        )

        XCTAssertTrue(reset.isEmpty)
    }

    func testNativeTimelineProjectionUsesSharedRenderStateStoreFreezeLifecycle() {
        let assistant = UIMessage.companion.assistant(prompt: "正在流式生成")
        let messageId = ChatMessageProjector.messageId(for: assistant)
        let streamedIDs: Set<String> = [messageId]
        let liveStore = ChatRenderStateStore()
        let frozenStore = ChatRenderStateStore()
        frozenStore.freeze(messageID: messageId, latestText: "冻结快照")

        let live = NativeTimelineProjector.build(
            messages: [assistant],
            event: .generationCompleted,
            streamedMessageIDs: streamedIDs,
            renderStateStore: liveStore,
            contentHashProvider: { _, _ in 1 }
        )
        let frozen = NativeTimelineProjector.build(
            messages: [assistant],
            event: .generationCompleted,
            streamedMessageIDs: streamedIDs,
            renderStateStore: frozenStore,
            contentHashProvider: { _, _ in 1 }
        )

        XCTAssertNotEqual(
            live.messageEntry(for: messageId)?.renderDigest,
            frozen.messageEntry(for: messageId)?.renderDigest
        )
    }

    func testNativeTimelineFrozenStreamingTailDoesNotRequestContentHash() {
        let assistant = UIMessage.companion.assistant(prompt: "正在流式生成")
        let messageId = ChatMessageProjector.messageId(for: assistant)
        var contentHashCallCount = 0

        let projection = NativeTimelineProjector.build(
            messages: [assistant],
            event: .assistantStreamDelta,
            isGenerationActive: true,
            viewportState: ChatViewportState(liveRenderingFarFromBottom: true),
            streamedMessageIDs: [messageId],
            renderStateStore: ChatRenderStateStore(),
            contentHashProvider: { _, _ in
                contentHashCallCount += 1
                return 1
            }
        )

        XCTAssertEqual(projection.messageEntry(for: messageId)?.renderState?.rendererMode, .frozen)
        XCTAssertEqual(contentHashCallCount, 0)
    }

    func testNativeTimelineProjectionCarriesRenderStateForNativeUIConsumption() {
        let assistant = UIMessage.companion.assistant(prompt: "正在流式生成")
        let messageId = ChatMessageProjector.messageId(for: assistant)
        let store = ChatRenderStateStore()
        store.freeze(messageID: messageId, latestText: "冻结快照")

        let projection = NativeTimelineProjector.build(
            messages: [assistant],
            event: .generationCompleted,
            viewportState: ChatViewportState(liveRenderingFarFromBottom: true),
            streamedMessageIDs: [messageId],
            renderStateStore: store,
            contentHashProvider: { _, _ in 1 }
        )
        let entry = projection.messageEntry(for: messageId)

        XCTAssertEqual(entry?.renderState?.rendererMode, .frozen)
        XCTAssertEqual(entry?.renderHasEverStreamed, true)
        XCTAssertEqual(entry?.liveMarkdownRenderingEnabled, false)
        XCTAssertEqual(entry?.frozenMarkdownSnapshot, "冻结快照")
    }

    func testAssistantHeaderPresentationEliminatesDuplicateBadgeAndEmptyContinuationHeader() {
        let primaryBranchable = MessageBubbleView.assistantHeaderPresentation(
            isAssistantContinuation: false,
            hasMultipleVariants: true,
            canBranch: true
        )
        XCTAssertTrue(primaryBranchable.showsHeaderRow)
        XCTAssertTrue(primaryBranchable.showsAgentName)
        XCTAssertFalse(primaryBranchable.showsVariantBadge, "variantSwitcher 可见时不再重复显示 variantBadge")
        XCTAssertTrue(primaryBranchable.showsVariantSwitcher)

        let primaryReadOnly = MessageBubbleView.assistantHeaderPresentation(
            isAssistantContinuation: false,
            hasMultipleVariants: true,
            canBranch: false
        )
        XCTAssertTrue(primaryReadOnly.showsHeaderRow)
        XCTAssertTrue(primaryReadOnly.showsAgentName)
        XCTAssertTrue(primaryReadOnly.showsVariantBadge, "只读多变体态应保留 variantBadge")
        XCTAssertFalse(primaryReadOnly.showsVariantSwitcher)

        let continuationBranchable = MessageBubbleView.assistantHeaderPresentation(
            isAssistantContinuation: true,
            hasMultipleVariants: true,
            canBranch: true
        )
        XCTAssertFalse(continuationBranchable.showsHeaderRow, "续答无可见 header 内容时不渲染空 HStack")
        XCTAssertFalse(continuationBranchable.showsAgentName)
        XCTAssertFalse(continuationBranchable.showsVariantBadge)
        XCTAssertTrue(continuationBranchable.showsVariantSwitcher)

        let continuationReadOnly = MessageBubbleView.assistantHeaderPresentation(
            isAssistantContinuation: true,
            hasMultipleVariants: true,
            canBranch: false
        )
        XCTAssertTrue(continuationReadOnly.showsHeaderRow)
        XCTAssertFalse(continuationReadOnly.showsAgentName)
        XCTAssertTrue(continuationReadOnly.showsVariantBadge)
        XCTAssertFalse(continuationReadOnly.showsVariantSwitcher)

        let continuationSingle = MessageBubbleView.assistantHeaderPresentation(
            isAssistantContinuation: true,
            hasMultipleVariants: false,
            canBranch: true
        )
        XCTAssertFalse(continuationSingle.showsHeaderRow)
        XCTAssertFalse(continuationSingle.showsVariantBadge)
        XCTAssertFalse(continuationSingle.showsVariantSwitcher)
    }

    func testNativeTimelineSuppressesSharedVariantChainOnAssistantContinuationsAndPreservesIndependentBranches() {
        let user = UIMessage.companion.user(prompt: "执行手机任务")
        let step1 = UIMessage.companion.assistant(prompt: "第一步说明")
        let step2 = UIMessage.companion.assistant(prompt: "第二步说明")
        let step3 = UIMessage.companion.assistant(prompt: "独立分支说明")
        let step1ID = ChatMessageProjector.messageId(for: step1)
        let step2ID = ChatMessageProjector.messageId(for: step2)
        let step3ID = ChatMessageProjector.messageId(for: step3)

        let sharedTwoOfTwo = IOSConversationStore.VariantInfo(variantCount: 2, selectedIndex: 1)
        let independentThreeOfThree = IOSConversationStore.VariantInfo(variantCount: 3, selectedIndex: 2)

        let projection = NativeTimelineProjector.build(
            messages: [user, step1, step2, step3],
            event: .conversationLoaded,
            variantInfoProvider: { index in
                switch index {
                case 1, 2: sharedTwoOfTwo
                case 3: independentThreeOfThree
                default: IOSConversationStore.VariantInfo(variantCount: 1, selectedIndex: 0)
                }
            },
            contentHashProvider: { _, _ in 1 }
        )

        XCTAssertEqual(projection.messageEntry(for: step1ID)?.isAssistantContinuation, false)
        XCTAssertEqual(projection.messageEntry(for: step1ID)?.variantInfo, NativeTimelineVariantInfo(variantCount: 2, selectedIndex: 1))
        XCTAssertEqual(projection.messageEntry(for: step1ID)?.hasMultipleVariants, true)

        XCTAssertEqual(projection.messageEntry(for: step2ID)?.isAssistantContinuation, true)
        XCTAssertNil(projection.messageEntry(for: step2ID)?.variantInfo, "同属一次重生成续答链的重复 2/2 必须收紧")
        XCTAssertEqual(projection.messageEntry(for: step2ID)?.hasMultipleVariants, false)

        XCTAssertEqual(projection.messageEntry(for: step3ID)?.isAssistantContinuation, true)
        XCTAssertEqual(projection.messageEntry(for: step3ID)?.variantInfo, NativeTimelineVariantInfo(variantCount: 3, selectedIndex: 2),
                       "拥有独立分支点的续答消息应保留合法切换能力")
        XCTAssertEqual(projection.messageEntry(for: step3ID)?.hasMultipleVariants, true)
    }

    func testNativeTimelineGlobalStatusOnlyDoesNotSwallowFirstVisibleVariantSwitcher() {
        let user = UIMessage.companion.user(prompt: "查询")
        let instant = KotlinInstant.companion.fromEpochMilliseconds(epochMilliseconds: 0)
        let hiddenReasoning = UIMessage(
            id: KotlinUuid.companion.random(),
            role: MessageRole.assistant,
            parts: [UIMessagePart.Reasoning(reasoning: "思考中", createdAt: instant, finishedAt: nil, metadata: nil)],
            annotations: [],
            createdAt: chatNowLocalDateTime(),
            finishedAt: nil,
            modelId: nil,
            usage: nil,
            translation: nil
        )
        let firstVisible = UIMessage.companion.assistant(prompt: "首条可见回答")
        let trailingContinuation = UIMessage.companion.assistant(prompt: "续答内容")
        let firstVisibleID = ChatMessageProjector.messageId(for: firstVisible)
        let trailingID = ChatMessageProjector.messageId(for: trailingContinuation)
        let sharedTwoOfTwo = IOSConversationStore.VariantInfo(variantCount: 2, selectedIndex: 1)

        let projection = NativeTimelineProjector.build(
            messages: [user, hiddenReasoning, firstVisible, trailingContinuation],
            event: .conversationLoaded,
            variantInfoProvider: { index in
                index >= 1 ? sharedTwoOfTwo : IOSConversationStore.VariantInfo(variantCount: 1, selectedIndex: 0)
            },
            contentHashProvider: { _, _ in 1 }
        )

        XCTAssertEqual(projection.messageEntry(for: firstVisibleID)?.isAssistantContinuation, false)
        XCTAssertEqual(projection.messageEntry(for: firstVisibleID)?.variantInfo, NativeTimelineVariantInfo(variantCount: 2, selectedIndex: 1))
        XCTAssertEqual(projection.messageEntry(for: trailingID)?.isAssistantContinuation, true)
        XCTAssertNil(projection.messageEntry(for: trailingID)?.variantInfo)
    }

    func testToolFactsCacheBackgroundWarmAndMetadataEpochInvalidation() async {
        NativeTimelineToolFactsCache.clearMemoryCache()
        let plainTool = UIMessagePart.Tool(
            toolCallId: "warm-1",
            toolName: "terminal_execute",
            input: #"{"cmd":"ls"}"#,
            output: [UIMessagePart.Text(text: #"{"ok":true,"stdout":"hello"}"#, metadata: nil)],
            approvalState: ToolApprovalState.Auto.shared,
            streamIndex: nil,
            metadata: nil
        )
        let imageTool = UIMessagePart.Tool(
            toolCallId: "warm-2",
            toolName: "generate_image",
            input: #"{"prompt":"sunset"}"#,
            output: [UIMessagePart.Image(url: "amber-image://1.png", metadata: nil)],
            approvalState: ToolApprovalState.Auto.shared,
            streamIndex: nil,
            metadata: nil
        )
        let message = UIMessage(
            id: KotlinUuid.companion.random(),
            role: MessageRole.assistant,
            parts: [plainTool, imageTool],
            annotations: [],
            createdAt: chatNowLocalDateTime(),
            finishedAt: nil,
            modelId: nil,
            usage: nil,
            translation: nil
        )

        nonisolated(unsafe) let warmMessages = [message]
        await Task.detached(priority: .userInitiated) {
            ChatKernelProjection.warmToolFacts(in: warmMessages)
        }.value

        let plainFacts = NativeTimelineToolFactsCache.facts(for: plainTool)
        XCTAssertEqual(plainFacts.toolCallId, "warm-1")
        XCTAssertEqual(plainFacts.toolName, "terminal_execute")
        XCTAssertFalse(plainFacts.isMediaBearing)
        XCTAssertFalse(plainFacts.isAutomationScreenshotTool)
        XCTAssertEqual(plainFacts.partHash, ChatPartSignature.hash(plainTool, exactText: true))

        let imageFacts = NativeTimelineToolFactsCache.facts(for: imageTool)
        XCTAssertTrue(imageFacts.isGenerateImage)
        XCTAssertTrue(imageFacts.isMediaBearing)
        XCTAssertEqual(imageFacts.directImageCount, 1)
        XCTAssertEqual(imageFacts.partHash, ChatPartSignature.hash(imageTool, exactText: true))

        let epochBefore = plainFacts.metadataMutationEpoch
        ChatTimelineUpdates.notePartMetadataMutated()
        let refreshed = NativeTimelineToolFactsCache.facts(for: plainTool)
        XCTAssertGreaterThan(refreshed.metadataMutationEpoch, epochBefore)
    }

    func testStatusOnlyToolUpdateBypassPreservesSignalsAndExitsOnMediaOrText() {
        let updates = ChatTimelineUpdates()
        let owner = UUID()
        updates.attach(owner: owner) { _, _ in true }
        defer { updates.detach(owner: owner) }

        var receivedSignalRevisions: [Int] = []
        let cancellable = updates.signals.sink { receivedSignalRevisions.append($0.revision) }
        defer { withExtendedLifetime(cancellable) {} }

        let assistantID = KotlinUuid.companion.random()
        let user = UIMessage.companion.user(prompt: "检查状态")
        func statusTool(_ id: String, stdout: String) -> UIMessagePart.Tool {
            UIMessagePart.Tool(
                toolCallId: id,
                toolName: "terminal_execute",
                input: "{}",
                output: [UIMessagePart.Text(text: #"{"ok":true,"stdout":"\#(stdout)"}"#, metadata: nil)],
                approvalState: ToolApprovalState.Auto.shared,
                streamIndex: nil,
                metadata: nil
            )
        }
        let sharedTools: [UIMessagePart] = (0..<10).map { statusTool("t-\($0)", stdout: "ok") }
        func statusAssistant(_ rev: Int) -> UIMessage {
            UIMessage(
                id: assistantID,
                role: MessageRole.assistant,
                parts: sharedTools + [statusTool("t-10", stdout: "step-\(rev)")],
                annotations: [],
                createdAt: chatNowLocalDateTime(),
                finishedAt: nil,
                modelId: nil,
                usage: nil,
                translation: nil
            )
        }

        // Initial structural publish establishes tracked messages.
        let initialMessages = [user, statusAssistant(0)]
        XCTAssertTrue(updates.publish(.init(revision: 1, reason: .toolCallStarted), messages: initialMessages))

        // Pure status-only tool updates bypass structural timeline re-projection while still emitting signals.
        let updatedMessages = [user, statusAssistant(1)]
        XCTAssertFalse(
            updates.publish(.init(revision: 2, reason: .toolResultAppended), messages: updatedMessages),
            "更新前后均为 isGlobalStatusOnly 且无新增媒体/正文时必须命中 O(1) 状态旁路"
        )
        XCTAssertEqual(receivedSignalRevisions, [1, 2], "命中旁路时 signals 通道仍必须照常送达活动条")
        XCTAssertNotNil(
            ChatPreparedMessageIdentityCache.shared.existingIdentity(for: updatedMessages[1]),
            "旁路必须同步更新 ChatPreparedMessageIdentityCache"
        )

        XCTAssertTrue(updates.structuralMessages.last === updatedMessages.last,
                      "An unrelated layout update must not resurrect the previous receipt")

        // Adding a media-bearing tool must exit bypass and publish structurally.
        let mediaTool = UIMessagePart.Tool(
            toolCallId: "img-1",
            toolName: "generate_image",
            input: #"{"prompt":"sky"}"#,
            output: [UIMessagePart.Image(url: "amber-image://sky.png", metadata: nil)],
            approvalState: ToolApprovalState.Auto.shared,
            streamIndex: nil,
            metadata: nil
        )
        let withMedia = UIMessage(
            id: assistantID,
            role: MessageRole.assistant,
            parts: sharedTools + [mediaTool],
            annotations: [],
            createdAt: chatNowLocalDateTime(),
            finishedAt: nil,
            modelId: nil,
            usage: nil,
            translation: nil
        )
        XCTAssertTrue(
            updates.publish(.init(revision: 3, reason: .toolResultAppended), messages: [user, withMedia]),
            "新增媒体工具必须退出 O(1) 状态旁路并触发结构发布"
        )
        XCTAssertEqual(receivedSignalRevisions, [1, 2, 3])
    }

    func testMessageContentIdentityIncrementalReuseAndEpochMatching() {
        let id = KotlinUuid.companion.random()
        let toolA = UIMessagePart.Tool(
            toolCallId: "a",
            toolName: "terminal_execute",
            input: "{}",
            output: [UIMessagePart.Text(text: "ok-a", metadata: nil)],
            approvalState: ToolApprovalState.Auto.shared,
            streamIndex: nil,
            metadata: nil
        )
        let textB = UIMessagePart.Text(text: "hello", metadata: nil)
        let msg1 = UIMessage(
            id: id,
            role: MessageRole.assistant,
            parts: [toolA, textB],
            annotations: [],
            createdAt: chatNowLocalDateTime(),
            finishedAt: nil,
            modelId: nil,
            usage: nil,
            translation: nil
        )
        let id1 = ChatMessageContentIdentity(msg1, index: 0)
        XCTAssertEqual(id1.messageId, ChatMessageProjector.messageId(for: msg1))
        XCTAssertTrue(id1.matches(msg1, trustingMetadataEpoch: true))
        XCTAssertFalse(id1.hasNonNilMetadata)

        let msg2 = UIMessage(
            id: id,
            role: MessageRole.assistant,
            parts: [toolA, UIMessagePart.Text(text: "hello world", metadata: nil)],
            annotations: [],
            createdAt: chatNowLocalDateTime(),
            finishedAt: nil,
            modelId: nil,
            usage: nil,
            translation: nil
        )
        let id2 = ChatMessageContentIdentity(msg2, index: 0, reusingFrom: id1)
        XCTAssertTrue(id2.matches(msg2, trustingMetadataEpoch: true))
        XCTAssertFalse(id2.hasNonNilMetadata)

        // Direct in-place metadata mutation is still detected by full `matches`.
        (toolA.output[0] as! UIMessagePart.Text).metadata = [:]
        XCTAssertFalse(id2.matches(msg2), "直接原地修改 metadata 仍须被严格 matches 检出")
        ChatTimelineUpdates.notePartMetadataMutated()
        XCTAssertFalse(id2.matches(msg2, trustingMetadataEpoch: true), "epoch 推进后 O(1) matches 也必须失效")
    }
}
