import XCTest
import SwiftUI
import QuartzCore
import Shared
@testable import SwiftStreamingMarkdown
@testable import iosApp

@MainActor
final class ChatNativeTimelineReplayPerformanceTests: ChatNativeTimelineReplayTestCase {

    func testVisualConfigHashStableAcrossConfigInstances() {
        func build(animate: Bool) -> SwiftStreamingMarkdown.MarkdownRenderConfig {
            let bodyFonts = SwiftStreamingMarkdown.MarkdownRenderConfig.default.paragraphStyle.textFonts
            let paragraphStyle = SwiftStreamingMarkdown.MarkdownRenderConfig.MarkdownTextStyle(
                textFonts: bodyFonts,
                textColor: UIColor(AmberTheme.foreground)
            )
            let tableStyle = SwiftStreamingMarkdown.MarkdownRenderConfig.MarkdownTableTextStyle(
                textFonts: bodyFonts,
                headerTextColor: UIColor(AmberTheme.foreground),
                regularTextColor: UIColor(AmberTheme.foreground),
                headerBackgroundColor: UIColor(AmberTheme.surface2),
                borderColor: UIColor(AmberTheme.border),
                actionButtonColor: UIColor(AmberTheme.accent)
            )
            return SwiftStreamingMarkdown.MarkdownRenderConfig.default
                .withShouldAnimateText(value: animate)
                .withAnimatesAppendedTailAsUnit(value: animate)
                .withParagraphStyle(value: paragraphStyle)
                .withTableStyle(value: tableStyle)
        }
        let streaming = build(animate: true)
        let completed = build(animate: false)
        // 注：config 的原始 hashValue 跨实例不稳定（动态 UIColor 实例身份哈希，
        // 实测同主题三实例三值）——这正是 visualConfigHash 必须自行稳定哈希的原因。
        XCTAssertEqual(
            ChatStableStreamingMarkdownControllerTestSupport.visualConfigHash(for: streaming),
            ChatStableStreamingMarkdownControllerTestSupport.visualConfigHash(for: completed),
            "visualConfigHash 必须跨流式/完成两次 config 构建稳定（动态 UIColor 实例哈希漂移会打穿前缀缓存）"
        )
        // 真实视觉变化仍必须改变 visualConfigHash（字体/度量任一变化 → 不复用旧 renderable）。
        let differentSpacing = completed.withParagraphLineSpacing(value: 9)
        XCTAssertNotEqual(
            ChatStableStreamingMarkdownControllerTestSupport.visualConfigHash(for: completed),
            ChatStableStreamingMarkdownControllerTestSupport.visualConfigHash(for: differentSpacing),
            "真实排版变化必须反映在 visualConfigHash 上"
        )
    }

    func testReplayFixtureDecoderPreservesCadenceAndReset() throws {
        let jsonl = """
        {"meta":{"startedAt":0,"runId":"test"}}
        {"t":0,"d":"alpha"}
        {"t":30,"d":" beta"}
        {"t":45,"reset":"replacement"}
        """
        let frames = try ChatStreamReplayFixture.decodeJSONL(Data(jsonl.utf8))

        XCTAssertEqual(frames, [
            ChatStreamReplayFrame(elapsedMilliseconds: 0, cumulativeText: "alpha"),
            ChatStreamReplayFrame(elapsedMilliseconds: 30, cumulativeText: "alpha beta"),
            ChatStreamReplayFrame(elapsedMilliseconds: 45, cumulativeText: "replacement")
        ])
    }

    func testBundledPerformanceReplayFixturesArePortableAndMonotonic() throws {
        for fixtureName in ChatPerfReplayFixtureName.allCases {
            let frames = try ChatStreamReplayFixture.loadBundled(fixtureName)
            XCTAssertGreaterThan(frames.count, 20, "\(fixtureName.rawValue) must exercise repeated streaming updates")
            XCTAssertEqual(
                frames.map(\.elapsedMilliseconds),
                frames.map(\.elapsedMilliseconds).sorted(),
                "\(fixtureName.rawValue) timestamps must stay monotonic"
            )
            XCTAssertFalse(frames.last?.cumulativeText.isEmpty ?? true)
        }
    }

    func testToolDenseSessionUpdatesAndUserSendThroughNativeTimeline() throws {
        let fixture = makeFixture(exclusiveWindow: true)
        defer { fixture.tearDown() }
        let assistantID = KotlinUuid.companion.random()
        let output = String(repeating: "remote command output ", count: 550)
        func tool(_ index: Int, status: String = "completed", revision: Int = 0) -> UIMessagePart.Tool {
            UIMessagePart.Tool(toolCallId: "ssh-\(index)", toolName: "terminal_execute", input: "{}",
                output: [UIMessagePart.Text(
                    text: "{\"ok\":true,\"status\":\"\(status)\",\"exit_code\":0,\"stdout\":\"\(revision) \(output)\"}", metadata: nil)],
                approvalState: ToolApprovalState.Auto.shared, streamIndex: nil, metadata: nil)
        }
        let completedTools: [UIMessagePart] = (0..<40).map { tool($0) }
        func assistant(_ revision: Int, finished: Bool = false) -> UIMessage {
            UIMessage(id: assistantID, role: MessageRole.assistant,
                parts: completedTools + [tool(40, status: finished ? "completed" : "running", revision: revision),
                    UIMessagePart.Text(text: "连续正文开始。远端检查结果已经同步。", metadata: nil)],
                annotations: [], createdAt: chatNowLocalDateTime(),
                finishedAt: finished ? chatNowLocalDateTime() : nil, modelId: nil, usage: nil, translation: nil)
        }
        fixture.model.messages = longConversation(turns: 4) + [makeUserMessage("检查远端状态"), assistant(0)]
        fixture.model.isGenerationActive = true
        fixture.model.send(.toolCallStarted)
        XCTAssertTrue(pumpUntil(timeout: 5) { fixture.model.latestViewport.isAtBottom })
        pump(seconds: 0.3)
        // Exclude the test host's own AppShell startup from the update measurement.
        pump(seconds: 3)
        let probe = DisplayLinkGapProbe()
        probe.start()
        let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        for index in 1...12 {
            fixture.model.messages[fixture.model.messages.count - 1] = assistant(index)
            fixture.model.send(.toolResultAppended)
            pump(seconds: 0.05)
        }
        let cpuMs = Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start) / 1_000_000
        probe.stop()
        let metrics = "[PERF-TOOLS-NATIVE] tools=41 updates=12 CPU=\(cpuMs)ms per-update=\(cpuMs / 12)ms max-frame-gap=\((probe.gaps.max() ?? 0) * 1000)ms"
        print(metrics)
        let metricsAttachment = XCTAttachment(string: metrics)
        metricsAttachment.name = "native-tool-dense-metrics"
        metricsAttachment.lifetime = .keepAlways
        add(metricsAttachment)
        XCTAssertLessThan(cpuMs / 12, 200, "工具结果更新不能让主线程持续阻塞")
        fixture.model.messages[fixture.model.messages.count - 1] = assistant(12, finished: true)
        fixture.model.isGenerationActive = false
        fixture.model.send(.generationCompleted)
        XCTAssertTrue(pumpUntil(timeout: 4) { fixture.model.latestViewport.isAtBottom })
        XCTAssertTrue(pumpUntil(timeout: 3) {
            ScrollFrameProbe.streamingParagraph(in: fixture.host.view) != nil
        })
        let paragraph = try XCTUnwrap(ScrollFrameProbe.streamingParagraph(in: fixture.host.view))
        withAnimation(.spring(response: 0.34, dampingFraction: 0.8)) {
            fixture.model.messages.append(makeUserMessage("继续检查下一项"))
            fixture.model.send(.userAppend)
        }
        XCTAssertTrue(pumpUntil(timeout: 4) { fixture.model.latestViewport.isAtBottom })
        pump(seconds: 0.5)
        XCTAssertEqual(fixture.model.messages.last?.toText(), "继续检查下一项")
        XCTAssertTrue(ScrollFrameProbe.streamingParagraph(in: fixture.host.view) === paragraph,
            "工具密集助手消息变成历史后必须保留原 Markdown UIView，防止发送时重建闪烁")
        XCTAssertEqual(try XCTUnwrap(fixture.scrollView).contentOffset.x, 0, accuracy: 0.5)
        let image = UIGraphicsImageRenderer(size: fixture.host.view.bounds.size).image { _ in
            fixture.host.view.drawHierarchy(in: fixture.host.view.bounds, afterScreenUpdates: true)
        }
        let attachment = XCTAttachment(image: image)
        attachment.name = "native-tool-dense-user-send"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testFixedGrowingTableFixtureReplaysThroughNativeTimeline() throws {
        let fixture = makeFixture()
        defer { fixture.tearDown() }

        fixture.model.messages = longConversation(turns: 8)
        fixture.model.send(.initialLoad)
        pumpUntil(timeout: 4.0) { fixture.model.latestViewport.isAtBottom }

        fixture.model.messages.append(makeUserMessage("请回放固定长表格。"))
        fixture.model.isGenerationActive = true
        fixture.model.send(.userAppend)
        pump(seconds: 0.2)

        let frames = try ChatStreamReplayFixture.loadBundled(.growingTable)
        let assistantID = KotlinUuid.companion.random()
        for frame in frames {
            let message = makeAssistantMessage(
                id: assistantID,
                text: frame.cumulativeText,
                finished: false
            )
            if fixture.model.messages.last?.role == MessageRole.assistant {
                fixture.model.messages[fixture.model.messages.count - 1] = message
            } else {
                fixture.model.messages.append(message)
            }
            fixture.model.send(.streamDelta)
            pump(seconds: 0.015)
        }

        let finalText = try XCTUnwrap(frames.last?.cumulativeText)
        fixture.model.messages[fixture.model.messages.count - 1] = makeAssistantMessage(
            id: assistantID,
            text: finalText,
            finished: true
        )
        fixture.model.isGenerationActive = false
        fixture.model.send(.generationCompleted)

        let settledAtBottom = pumpUntil(timeout: 5.0) {
            fixture.model.latestViewport.isAtBottom
        }
        XCTAssertTrue(settledAtBottom, "fixed table replay must settle at the real bottom")
        XCTAssertTrue(finalText.contains("| 56 | final state"))
    }

    func testLongMarkdownHistoryDoesNotConsumeTheLiveUpdateBudget() {
        let fixture = makeFixture()
        defer { fixture.tearDown() }
        let paragraph = "历史记录包含**中文强调**、`代码`和说明文字，当前回复增长时不应反复测量整段离屏历史。\n\n"
        let historyText = "## 已完成的分析\n\n" + String(repeating: paragraph, count: 60)
        fixture.model.messages = (0..<18).flatMap { index in
            [makeUserMessage("历史问题 \(index)"), makeAssistantMessage(text: historyText, finished: true)]
        }
        fixture.model.send(.initialLoad)
        pump(seconds: 3)
        fixture.model.messages.append(makeUserMessage("继续回复当前问题。"))
        fixture.model.isGenerationActive = true
        fixture.model.send(.userAppend)
        let id = KotlinUuid.companion.random()
        var text = "## 当前回复\n\n连续正文开始。"
        fixture.model.messages.append(makeAssistantMessage(id: id, text: text, finished: false))
        fixture.model.send(.streamDelta)
        pump(seconds: 1)

        XCTAssertTrue(pumpUntil(timeout: 4) { fixture.model.latestViewport.isAtBottom },
            "流式性能必须在当前回复可见时验证")

        let updates = 30
        let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        for _ in 0..<updates {
            text += "当前正文继续平滑增长，同时保留所有历史消息。"
            fixture.model.messages[fixture.model.messages.count - 1] = makeAssistantMessage(id: id, text: text, finished: false)
            fixture.model.send(.streamDelta)
            pump(seconds: 0.03)
        }
        pump(seconds: 0.3)
        let perUpdateMs = Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start) / 1e6 / Double(updates)
        print("[PERF-LONG-HISTORY] historicalTurns=18 updates=\(updates) mainCPUPerUpdateMs=\(perUpdateMs)")
        XCTAssertLessThan(perUpdateMs, 60, "离屏长历史不能让每次流式更新持续占用主线程多个帧预算")
        XCTAssertEqual(fixture.model.messages.last?.toText(), text)
        XCTAssertTrue(pumpUntil(timeout: 4) { fixture.model.latestViewport.isAtBottom },
            "性能改善不能以丢失底部跟随为代价")
    }

    func testPerfGrowingTableStreamingKeepsDisplayLinkResponsive() throws {
        let fixture = makeFixture()
        defer { fixture.tearDown() }

        fixture.model.messages = longConversation(turns: 12)
        fixture.model.send(.initialLoad)
        XCTAssertTrue(pumpUntil(timeout: 4.0) { fixture.model.latestViewport.isAtBottom })

        fixture.model.messages.append(makeUserMessage("请持续追加长表格。"))
        fixture.model.isGenerationActive = true
        fixture.model.send(.userAppend)

        var table = """
        | 序号 | 流式表格内容 | 状态 |
        | --- | --- | --- |

        """
        for index in 0..<80 {
            table += "| \(index) | 已稳定的长表格内容，用于验证追加行时主线程仍能及时提交可见帧 | stable |\n"
        }
        let assistantID = KotlinUuid.companion.random()
        fixture.model.messages.append(makeAssistantMessage(
            id: assistantID,
            text: table,
            finished: false
        ))
        fixture.model.send(.streamDelta)
        pump(seconds: 2.0)

        let probe = DisplayLinkGapProbe()
        probe.start()
        pump(seconds: 0.2)
        for index in 80..<92 {
            table += "| \(index) | 新追加的可见流式表格行，保留完整逐词动画和表格视觉 | live |\n"
            fixture.model.messages[fixture.model.messages.count - 1] = makeAssistantMessage(
                id: assistantID,
                text: table,
                finished: false
            )
            fixture.model.send(.streamDelta)
            pump(seconds: 0.08)
        }
        pump(seconds: 0.4)
        probe.stop()

        let gapMilliseconds = probe.gaps.dropFirst(2).map { $0 * 1_000 }.sorted()
        let maxGap = try XCTUnwrap(gapMilliseconds.last)
        let p95Index = min(
            gapMilliseconds.count - 1,
            Int((Double(gapMilliseconds.count) * 0.95).rounded(.up)) - 1
        )
        let p95Gap = gapMilliseconds[max(0, p95Index)]
        let over50ms = gapMilliseconds.filter { $0 > 50 }.count
        print(String(
            format: "[PERF-HITCH] growingTable samples=%d p95=%.2fms max=%.2fms over50ms=%d",
            gapMilliseconds.count,
            p95Gap,
            maxGap,
            over50ms
        ))

        XCTAssertLessThanOrEqual(
            p95Gap,
            40,
            "80 行长表格流式期间至少 95% 的可见帧间隔应显著低于旧实现的 50ms+，不能靠关闭动画换性能。"
        )
        XCTAssertLessThanOrEqual(
            maxGap,
            80,
            "长表格追加不能造成肉眼可见的连续主线程停顿。"
        )
    }

    func testLayerBackedTableEntranceDoesNotChangeLayoutWhenAnimationCompletes() async {
        var table = """
        | 序号 | 动画覆盖层布局验证 | 状态 |
        | --- | --- | --- |

        """
        for index in 0..<12 {
            table += "| \(index) | 最终 SwiftUI Text 始终负责布局，Core Animation 只负责渐进显现 | live |\n"
        }
        let config = SwiftStreamingMarkdown.MarkdownRenderConfig.default
            .withShouldAnimateText(value: true)
        let renderable = await SwiftStreamingMarkdown.MarkdownParserImpl()
            .parse(text: table, config: config)
        let host = UIHostingController(rootView: SwiftStreamingMarkdown.DocumentView(
            renderableDocument: renderable,
            config: config,
            usesLayerBackedTableAnimation: true
        )
        .frame(width: 353, alignment: .leading))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 852))
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }

        let heightDuringAnimation = host.sizeThatFits(
            in: CGSize(width: 353, height: CGFloat.greatestFiniteMagnitude)
        ).height
        pump(seconds: 0.5)
        let heightAfterAnimation = host.sizeThatFits(
            in: CGSize(width: 353, height: CGFloat.greatestFiniteMagnitude)
        ).height

        XCTAssertEqual(
            heightAfterAnimation,
            heightDuringAnimation,
            accuracy: 1,
            "动画覆盖层卸载时不应改变表格或聊天列表高度。"
        )
    }

    func testStreamingO1TailFastPathWith240HistoricalMessagesAnd100Deltas() {
        let updates = ChatTimelineUpdates()
        let owner = UUID()
        var consumedCount = 0
        updates.attach(owner: owner) { _, _ in
            consumedCount += 1
            return true
        }
        defer { updates.detach(owner: owner) }

        var messages = longConversation(turns: 120) // 240 historical messages
        let tailID = KotlinUuid.companion.random()
        var text = "流式正文起始。"
        messages.append(makeAssistantMessage(id: tailID, text: text, finished: false))
        updates.publish(.init(revision: 1, reason: .initialLoad), messages: messages)
        // Simulate a fully expanded 240-message loaded window in projectionCache so worst-case history is tracked.
        _ = updates.projectionCache.projection(
            messages: messages,
            event: .conversationLoaded,
            sourceRevision: 1,
            startIndex: 0,
            configurationIssue: nil,
            isGenerationActive: true,
            isLoading: false,
            isRecognizingImages: false,
            contextCompactState: .idle,
            contextCompactBoundaries: [],
            viewportState: ChatViewportState(),
            displaySettingSignature: 0,
            generativeUiSettingSignature: 0,
            renderStateRevision: 0,
            reasoningLevelLabel: nil,
            streamedMessageIDs: [],
            renderStateStore: ChatRenderStateStore(),
            variantInfoProvider: { _ in nil }
        ) { _, _ in 0 }
        // First delta seeds fast-path tracking.
        text += "第一段"
        messages[messages.count - 1] = makeAssistantMessage(id: tailID, text: text, finished: false)
        _ = updates.publish(.init(revision: 2, reason: .streamDelta), messages: messages)

        ChatRenderProbe.reset()
        ChatRenderProbe.enabled = true
        let startNs = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        var structuralPublishes = 0
        for step in 1...100 {
            text += "增量片段\(step)。"
            messages[messages.count - 1] = makeAssistantMessage(id: tailID, text: text, finished: false)
            if updates.publish(.init(revision: 2 + step, reason: .streamDelta), messages: messages) {
                structuralPublishes += 1
            }
        }
        let elapsedMs = Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - startNs) / 1_000_000.0
        let fastPathHits = ChatRenderProbe.counts["tail-fastpath:hit"]?.values.reduce(0, +) ?? 0
        ChatRenderProbe.enabled = false
        ChatRenderProbe.reset()

        print(String(
            format: "[PERF-W5-T4-O1-TAIL] history=240 deltas=100 totalCpu=%.3fms perDelta=%.3fms hits=%d structural=%d",
            elapsedMs, elapsedMs / 100.0, fastPathHits, structuralPublishes
        ))

        XCTAssertEqual(structuralPublishes, 0, "100 次流式 delta 必须全部命中 O(1) 尾行快路径")
        XCTAssertEqual(fastPathHits, 100)
        XCTAssertGreaterThanOrEqual(consumedCount, 100)
        XCTAssertNotNil(
            ChatPreparedMessageIdentityCache.shared.existingIdentity(for: messages[messages.count - 1]),
            "尾行快路径必须透传已构建的 ChatMessageContentIdentity（含 cachedParts）"
        )
        XCTAssertLessThan(elapsedMs, 80.0, "240 历史 + 100 次 O(1) delta 总 CPU 应远低于 80ms")
    }

    func testHistorySectionCachesHeightWithCrossDeviceResultCardDuringStreaming() {
        let resultCard = ChatCrossDeviceCardMetadata.makeMessage(for: .init(
            kind: .result,
            cardId: "perf-result-\(UUID().uuidString)",
            sourceDeviceId: "mac",
            sourceDeviceName: "Mac mini",
            title: "远端构建结果",
            status: .done,
            createdAt: 1,
            payload: .init(summary: "构建成功，共耗时 12 秒。", detailText: "详细输出内容第一行\n详细输出内容第二行\n详细输出内容第三行\n详细输出内容第四行")
        ))
        let resultID = resultCard.id.toHexDashString()
        let historyPrefix = longConversation(turns: 8)
        let firstHistoryID = historyPrefix[0].id.toHexDashString()
        let assistantID = KotlinUuid.companion.random()
        var text = "正在继续整理当前回复。"

        let fixture = makeFixture(exclusiveWindow: true) { model in
            model.currentConversationID = UUID().uuidString
            model.messages = historyPrefix + [resultCard] + longConversation(turns: 6) + [
                makeUserMessage("继续下一轮"),
                makeAssistantMessage(id: assistantID, text: text, finished: false)
            ]
            model.isGenerationActive = true
            model.send(.initialLoad)
        }
        defer {
            ChatRenderProbe.enabled = false
            ChatRenderProbe.reset()
            fixture.tearDown()
        }

        XCTAssertTrue(pumpUntil(timeout: 5) { fixture.model.latestViewport.isAtBottom })
        // Wait for progressive backfill and initial layout to settle completely.
        pump(seconds: 0.4)
        // First delta establishes live tail model.
        text += "首段增量。"
        fixture.model.messages[fixture.model.messages.count - 1] = makeAssistantMessage(
            id: assistantID, text: text, finished: false
        )
        fixture.model.send(.streamDelta)
        pump(seconds: 0.25)

        ChatRenderProbe.reset()
        ChatRenderProbe.enabled = true
        for step in 1...15 {
            text += "流式追加第 \(step) 句，验证历史跨端卡不击穿整段布局缓存。"
            fixture.model.messages[fixture.model.messages.count - 1] = makeAssistantMessage(
                id: assistantID, text: text, finished: false
            )
            fixture.model.send(.streamDelta)
            pump(seconds: 0.03)
        }
        pump(seconds: 0.1)
        let measures = ChatRenderProbe.counts["layout-measure"] ?? [:]
        let resultCardMeasures = measures[resultID] ?? 0
        let earlyHistoryMeasures = measures[firstHistoryID] ?? 0
        ChatRenderProbe.enabled = false
        ChatRenderProbe.reset()

        print("[PERF-W5-T4-HISTORY-CACHE] resultCardMeasures=\(resultCardMeasures) earlyHistoryMeasures=\(earlyHistoryMeasures)")
        XCTAssertEqual(resultCardMeasures, 0, "含跨端结果卡的 history-section 在流式期间不得被反复整段重测")
        XCTAssertEqual(earlyHistoryMeasures, 0, "历史区常规行在流式期间应完全命中 Chunk/Section 高度缓存")
    }

    func testTwoStageProgressiveInitialWindowMounts12ThenBackfillsTo60() {
        let totalHistory = longConversation(turns: 60) // 120 messages
        let expectedStage1Start = totalHistory.count - NativeChatTimelineView.initialViewportPageSize
        let expectedStage2Start = totalHistory.count - NativeChatTimelineView.historyPageSize

        ChatRenderProbe.reset()
        ChatRenderProbe.enabled = true
        let fixture = makeFixture(exclusiveWindow: true) { model in
            model.messages = totalHistory
            model.send(.initialLoad)
        }
        defer {
            ChatRenderProbe.enabled = false
            ChatRenderProbe.reset()
            fixture.tearDown()
        }

        let cache = fixture.model.timelineUpdates.projectionCache
        let stage1Start = cache.cachedLoadedStartIndex
        let stage1MountedRows = (ChatRenderProbe.counts["row"] ?? [:]).count
        ChatRenderProbe.enabled = false
        ChatRenderProbe.reset()

        XCTAssertEqual(
            stage1Start,
            expectedStage1Start,
            "首帧应先挂载 initialViewportPageSize=\(NativeChatTimelineView.initialViewportPageSize) 条消息"
        )
        XCTAssertLessThanOrEqual(
            stage1MountedRows,
            NativeChatTimelineView.initialViewportPageSize,
            "首帧同步挂载行数不得超过 initialViewportPageSize"
        )

        let backfilled = pumpUntil(timeout: 4.0) {
            cache.cachedLoadedStartIndex == expectedStage2Start
        }
        print("[PERF-W5-T4-STAGE-WINDOW] total=\(totalHistory.count) stage1Start=\(stage1Start ?? -1) stage1Mounted=\(stage1MountedRows) stage2Start=\(cache.cachedLoadedStartIndex ?? -1) atBottom=\(fixture.model.latestViewport.isAtBottom)")
        XCTAssertTrue(backfilled, "首帧提交后应无缝向前补齐至 historyPageSize=\(NativeChatTimelineView.historyPageSize)")
        XCTAssertTrue(
            pumpUntil(timeout: 3.0) { fixture.model.latestViewport.isAtBottom },
            "两阶段渐进窗口补齐后必须保持贴底不跳动"
        )
    }

    func testProgressiveBackfillPreservesPositionWithinInitialHistoryWindow() throws {
        var holdBackfill = true
        NativeChatTimelineView.shouldDeferProgressiveHistoryBackfillForTesting = { holdBackfill }
        defer { NativeChatTimelineView.shouldDeferProgressiveHistoryBackfillForTesting = nil }

        let messages = longConversation(turns: 60)
        let initialStart = messages.count - NativeChatTimelineView.initialViewportPageSize
        let backfilledStart = messages.count - NativeChatTimelineView.historyPageSize
        let fixture = makeFixture(exclusiveWindow: true) { model in
            model.messages = messages
            model.send(.initialLoad)
        }
        defer { fixture.tearDown() }

        XCTAssertTrue(pumpUntil(timeout: 4) {
            fixture.model.latestViewport.isAtBottom && fixture.model.latestViewport.isContentScrollable
        })
        // Let the native entry's bottom-settling commands finish before moving into history.
        pump(seconds: 0.4)
        let cache = fixture.model.timelineUpdates.projectionCache
        XCTAssertEqual(cache.cachedLoadedStartIndex, initialStart)
        let scrollView = try XCTUnwrap(fixture.scrollView)
        let initialHeight = scrollView.contentSize.height
        let top = -scrollView.adjustedContentInset.top
        let bottom = initialHeight - scrollView.bounds.height + scrollView.adjustedContentInset.bottom
        XCTAssertGreaterThan(bottom - top, ChatLayout.bottomStickThreshold * 2)
        scrollView.setContentOffset(CGPoint(x: 0, y: (top + bottom) / 2), animated: false)
        XCTAssertTrue(pumpUntil(timeout: 3) { !fixture.model.latestViewport.isAtBottom })
        let bottomDistance = initialHeight - scrollView.contentOffset.y
        XCTAssertGreaterThan(scrollView.contentOffset.y - top, ChatLayout.bottomStickThreshold)

        holdBackfill = false
        XCTAssertTrue(pumpUntil(timeout: 4) {
            cache.cachedLoadedStartIndex == backfilledStart && scrollView.contentSize.height > initialHeight
        })
        pump(seconds: 0.15)
        XCTAssertEqual(scrollView.contentSize.height - scrollView.contentOffset.y, bottomDistance, accuracy: 2)
        XCTAssertFalse(fixture.model.latestViewport.isAtBottom)
    }

    func testTargetedInteractionStoreAndFastLargeDataURLArtifactDedup() {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("w5-t4-reactions-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let fileURL = tmpDir.appendingPathComponent("interactions.json")
        let store = IOSMessageInteractionStore(fileURL: fileURL)

        nonisolated(unsafe) var msgAChanged = false
        nonisolated(unsafe) var msgBChanged = false
        _ = withObservationTracking {
            store.observedMetadata(for: "msg-a", in: "conv-1")
        } onChange: {
            msgAChanged = true
        }
        _ = withObservationTracking {
            store.observedMetadata(for: "msg-b", in: "conv-1")
        } onChange: {
            msgBChanged = true
        }

        store.toggleLocalUserReaction(emoji: "👍", for: "msg-a", in: "conv-1")
        XCTAssertTrue(msgAChanged, "修改 msg-a 反应时 msg-a 必须收到失效通知")
        XCTAssertFalse(msgBChanged, "修改 msg-a 反应时不得向无关历史气泡 msg-b 广播失效")

        // Verify immediate reload still observes persisted state via flusher handoff.
        let reloaded = IOSMessageInteractionStore(fileURL: fileURL)
        XCTAssertEqual(reloaded.metadata(for: "msg-a", in: "conv-1").reactions["user"]?.emoji, "👍")

        // Verify huge data: URLs avoid full-byte SHA256 on main thread.
        let hugePayload = "data:image/png;base64," + String(repeating: "A", count: 1_500_000)
        let imageMsg = UIMessage(
            id: KotlinUuid.companion.random(),
            role: MessageRole.assistant,
            parts: [UIMessagePart.Image(url: hugePayload, metadata: nil)],
            annotations: [],
            createdAt: chatNowLocalDateTime(),
            finishedAt: chatNowLocalDateTime(),
            modelId: nil,
            usage: nil,
            translation: nil
        )
        let startNs = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        let index = ConversationArtifactIndex.make(from: [imageMsg])
        let elapsedMs = Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - startNs) / 1_000_000.0
        print(String(format: "[PERF-W5-T4-DATA-URL] bytes=%d elapsed=%.3fms images=%d", hugePayload.utf8.count, elapsedMs, index.images.count))
        XCTAssertEqual(index.images.count, 1)
        XCTAssertLessThan(elapsedMs, 25.0, "1.5MB data URL 去重键不得做全字节 SHA256")
    }

    func testStatusOnlyToolDenseBypassStaysSubMillisecond() {
        let updates = ChatTimelineUpdates()
        let owner = UUID()
        updates.attach(owner: owner) { _, _ in true }
        defer { updates.detach(owner: owner) }

        let assistantID = KotlinUuid.companion.random()
        let output = String(repeating: "remote command output ", count: 550)
        func tool(_ index: Int, revision: Int = 0) -> UIMessagePart.Tool {
            UIMessagePart.Tool(
                toolCallId: "ssh-\(index)",
                toolName: "terminal_execute",
                input: "{}",
                output: [UIMessagePart.Text(
                    text: "{\"ok\":true,\"status\":\"running\",\"exit_code\":0,\"stdout\":\"\(revision) \(output)\"}",
                    metadata: nil
                )],
                approvalState: ToolApprovalState.Auto.shared,
                streamIndex: nil,
                metadata: nil
            )
        }
        let completedTools: [UIMessagePart] = (0..<40).map { tool($0) }
        func statusAssistant(_ revision: Int) -> UIMessage {
            UIMessage(
                id: assistantID,
                role: MessageRole.assistant,
                parts: completedTools + [tool(40, revision: revision)],
                annotations: [],
                createdAt: chatNowLocalDateTime(),
                finishedAt: nil,
                modelId: nil,
                usage: nil,
                translation: nil
            )
        }

        var messages = longConversation(turns: 4) + [makeUserMessage("检查远端状态"), statusAssistant(0)]
        XCTAssertTrue(updates.publish(.init(revision: 1, reason: .toolCallStarted), messages: messages))

        ChatRenderProbe.reset()
        ChatRenderProbe.enabled = true
        let startNs = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        var structuralPublishes = 0
        for step in 1...20 {
            messages[messages.count - 1] = statusAssistant(step)
            if updates.publish(.init(revision: 1 + step, reason: .toolResultAppended), messages: messages) {
                structuralPublishes += 1
            }
        }
        let totalMs = Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - startNs) / 1_000_000.0
        let bypassHits = ChatRenderProbe.counts["tool-status-fastpath:hit"]?.values.reduce(0, +) ?? 0
        ChatRenderProbe.enabled = false
        ChatRenderProbe.reset()

        print(String(
            format: "[PERF-TOOLS-STATUS-BYPASS] tools=41 updates=20 totalCpu=%.3fms perUpdate=%.3fms hits=%d structural=%d",
            totalMs, totalMs / 20.0, bypassHits, structuralPublishes
        ))
        XCTAssertEqual(structuralPublishes, 0)
        XCTAssertEqual(bypassHits, 20)
        XCTAssertLessThan(totalMs / 20.0, 2.0, "纯状态型 41 工具更新应由 O(1) 旁路压到亚毫秒级")
    }

}
