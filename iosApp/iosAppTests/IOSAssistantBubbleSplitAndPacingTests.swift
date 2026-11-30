import XCTest
import SwiftUI
import UIKit
@preconcurrency import Shared
@testable import iosApp

@MainActor
final class IOSAssistantBubbleSplitAndPacingTests: XCTestCase {

    // MARK: - Explicit <amber-split/> Bubble Splitting

    func testWithoutSplitTagAlwaysRemainsSingleBubbleRegardlessOfBlankLinesHeadingsAndRules() {
        let reply = """
        # 总结

        第一段内容说明。

        ---

        - 列表项 A
        - 列表项 B

        最后一段收尾。
        """
        XCTAssertEqual(splitExplicitAssistantBubbles(text: reply), [reply])
        XCTAssertEqual(splitExplicitAssistantBubbles(text: reply, stripIncompleteStreamingTail: true), [reply])
        XCTAssertEqual(stripAssistantBubbleSplitMarkers(text: reply), reply)
    }

    func testExplicitSplitTagSplitsOutsideFencedCodeAndDisplayMathOnly() {
        let reply = """
        先给你看示例：

        ```markdown
        第一行
        <amber-split/>
        仍在代码块内
        ```

        ~~~text
        波浪线围栏
        <amber-split/>
        也不拆
        ~~~

        $$
        a + b
        <amber-split/>
        c + d
        $$

        <amber-split/>

        顺便提醒一句，今晚记得早点休息。
        """

        let bubbles = splitExplicitAssistantBubbles(text: reply)
        XCTAssertEqual(bubbles.count, 2)
        XCTAssertTrue(bubbles[0].contains("仍在代码块内"))
        XCTAssertTrue(bubbles[0].contains("也不拆"))
        XCTAssertTrue(bubbles[0].contains("c + d"))
        XCTAssertEqual(bubbles[0].components(separatedBy: "<amber-split/>").count - 1, 3, "Markers inside code and math fences must stay verbatim")
        XCTAssertEqual(bubbles[1], "顺便提醒一句，今晚记得早点休息。")

        let stripped = stripAssistantBubbleSplitMarkers(text: reply)
        XCTAssertEqual(stripped.components(separatedBy: "<amber-split/>").count - 1, 3, "Only the outer split tag should be replaced with paragraph break")
        XCTAssertTrue(stripped.hasSuffix("\n\n顺便提醒一句，今晚记得早点休息。"))
    }

    func testCaseInsensitiveAndSpacingVariantsOfSplitTag() {
        let reply = "第一条\n<AMBER-SPLIT />\n第二条\n<amber-split>\n第三条"
        XCTAssertEqual(splitExplicitAssistantBubbles(text: reply), ["第一条", "第二条", "第三条"])
        XCTAssertTrue(isStandaloneAssistantBubbleSplitLine("<amber-split/>"))
        XCTAssertTrue(isStandaloneAssistantBubbleSplitLine("<AMBER-SPLIT />"))
        XCTAssertTrue(isStandaloneAssistantBubbleSplitLine("<amber-split>"))
        XCTAssertFalse(isStandaloneAssistantBubbleSplitLine("前缀 <amber-split/>"))
    }

    func testOrphanRuleDroppedAndOrphanHeadingsMergedIntoAdjacentBubbles() {
        let reply = """
        第一部分
        <amber-split/>
        ---
        <amber-split/>
        ***
        <amber-split/>
        ___
        <amber-split/>
        ## 下一节标题
        <amber-split/>
        正文紧跟标题
        <amber-split/>
        ### 末尾孤立标题
        """

        let bubbles = splitExplicitAssistantBubbles(text: reply)
        XCTAssertEqual(bubbles, [
            "第一部分",
            "## 下一节标题\n\n正文紧跟标题\n\n### 末尾孤立标题"
        ])
    }

    func testStreamingIncompleteTailHidingAndMidSentenceLessThanSafety() {
        // Lone '<' at line start is hidden while streaming
        XCTAssertEqual(
            splitExplicitAssistantBubbles(text: "第一句\n<", stripIncompleteStreamingTail: true),
            ["第一句"]
        )
        // Lone '<' mid-sentence (e.g. "x <") is preserved
        XCTAssertEqual(
            splitExplicitAssistantBubbles(text: "判断条件 x <", stripIncompleteStreamingTail: true),
            ["判断条件 x <"]
        )
        // 2+ matching prefix chars ("<a", "<am", "<amber-spli") are always hidden while streaming
        XCTAssertEqual(
            splitExplicitAssistantBubbles(text: "第一句<a", stripIncompleteStreamingTail: true),
            ["第一句"]
        )
        XCTAssertEqual(
            splitExplicitAssistantBubbles(text: "第一句\n<amber-spli", stripIncompleteStreamingTail: true),
            ["第一句"]
        )
        XCTAssertEqual(
            splitExplicitAssistantBubbles(text: "第一句\n<amber-split/", stripIncompleteStreamingTail: true),
            ["第一句"]
        )
        // Complete tag with no second bubble text yet keeps single bubble
        XCTAssertEqual(
            splitExplicitAssistantBubbles(text: "第一句\n<amber-split/>", stripIncompleteStreamingTail: true),
            ["第一句"]
        )
        // Once second bubble content arrives, streaming and settled splits match 100%
        let full = "第一句\n<amber-split/>\n第二句"
        XCTAssertEqual(
            splitExplicitAssistantBubbles(text: full, stripIncompleteStreamingTail: true),
            splitExplicitAssistantBubbles(text: full, stripIncompleteStreamingTail: false)
        )
        // Non-matching tag like "<div>" is preserved
        XCTAssertEqual(
            splitExplicitAssistantBubbles(text: "保留 <div", stripIncompleteStreamingTail: true),
            ["保留 <div"]
        )
    }

    func testStripAssistantBubbleSplitMarkersFastPathAndParagraphJoining() {
        let plain = "普通文本没有尖括号\n\n第二段"
        XCTAssertEqual(stripAssistantBubbleSplitMarkers(text: plain), plain)

        let tagged = "第一条内容\n<amber-split/>\n第二条内容"
        XCTAssertEqual(stripAssistantBubbleSplitMarkers(text: tagged), "第一条内容\n\n第二条内容")

        let streamingTail = "第一条内容\n<amber-sp"
        XCTAssertEqual(
            stripAssistantBubbleSplitMarkers(text: streamingTail, stripIncompleteStreamingTail: true),
            "第一条内容"
        )
    }

    func testSegmentedCommitPolicyCommitsAtStandaloneSplitLineOutsideFences() {
        let tightSplit = "第一条说完。\n<amber-split/>\n第二条还在输入"
        XCTAssertEqual(
            ChatSegmentedMarkdownCommitPolicy.committedPrefix(in: tightSplit, isStreaming: true),
            "第一条说完。"
        )
        XCTAssertEqual(
            ChatSegmentedMarkdownCommitPolicy.committedPrefix(in: tightSplit, isStreaming: false),
            tightSplit
        )

        let insideFence = "```md\n行一\n<amber-split/>\n还在代码块"
        XCTAssertEqual(
            ChatSegmentedMarkdownCommitPolicy.committedPrefix(in: insideFence, isStreaming: true),
            ""
        )
    }

    // MARK: - Strip Sites & Prompt Injection Wiring

    func testCopyShareExportPreviewAndPinningNeverLeakSplitMarker() {
        let assistantMsg = UIMessage.companion.assistant(
            prompt: "已帮你整理好要点。\n<amber-split/>\n顺便提醒一下明天早上开会。"
        )
        let copied = MessageBubbleView.copyText(for: assistantMsg)
        XCTAssertFalse(copied.contains(ASSISTANT_BUBBLE_SPLIT_TAG))
        XCTAssertEqual(copied, "已帮你整理好要点。\n\n顺便提醒一下明天早上开会。")

        let share = IOSConversationExporter.shareText(for: assistantMsg)
        XCTAssertFalse(share.contains(ASSISTANT_BUBBLE_SPLIT_TAG))

        let quotePreview = MacGatewayCloudDialogueReplyTo.sanitizedPreview(from: assistantMsg.toText())
        XCTAssertFalse(quotePreview.contains(ASSISTANT_BUBBLE_SPLIT_TAG))
        XCTAssertTrue(quotePreview.contains("已帮你整理好要点。"))

        let botPreview = SpecialistBotStore.sanitizePreview(assistantMsg.toText())
        XCTAssertFalse(botPreview.contains(ASSISTANT_BUBBLE_SPLIT_TAG))

        let listPreview = ConversationListPreviewGenerator.sanitize("开会提醒\n<amber-split/>\n详情")
        XCTAssertFalse(listPreview.contains(ASSISTANT_BUBBLE_SPLIT_TAG))

        let pinned = ChatArtifactPinning.snippet(
            messageID: ChatMessageProjector.messageId(for: assistantMsg),
            text: assistantMsg.toText(),
            kind: .message,
            messages: [assistantMsg]
        )
        XCTAssertNotNil(pinned)
        XCTAssertFalse(pinned?.text.contains(ASSISTANT_BUBBLE_SPLIT_TAG) ?? true)
    }

    func testSpecialistBotSystemPromptContainsBubbleSplitGuidance() {
        let bot = SpecialistBot(
            id: "bot-1",
            name: "日程助理",
            instructions: "负责提醒日程",
            conversationId: UUID().uuidString.lowercased()
        )
        let prompt = SpecialistBotStore.buildSpecialistBotSystemPrompt(bot: bot)
        XCTAssertTrue(prompt.contains(ASSISTANT_BUBBLE_SPLIT_PROMPT))
        XCTAssertTrue(prompt.contains(ASSISTANT_BUBBLE_SPLIT_TAG))
    }

    func testMainDialogueSystemPromptInjectsBubbleSplitGuidance() {
        let suiteName = "IOSAssistantBubbleSplitAndPacingTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let sharedSettings = IOSSharedSettingsStore(userDefaults: defaults)
        let viewModel = ChatViewModel(
            settingsStore: SettingsStore(userDefaults: defaults),
            sharedSettings: sharedSettings
        )
        let prepared = viewModel.preparedUploadMessagesForTesting([
            UIMessage.companion.user(prompt: "你好")
        ])
        let systemText = prepared
            .filter { $0.role == MessageRole.system }
            .map { $0.toText() }
            .joined(separator: "\n")
        XCTAssertTrue(systemText.contains(ASSISTANT_BUBBLE_SPLIT_PROMPT))
        XCTAssertTrue(systemText.contains(ASSISTANT_BUBBLE_SPLIT_TAG))
    }

    func testPlainDisplayTextAndCloudProactiveCardStripMarkers() {
        let assistantMsg = UIMessage.companion.assistant(
            prompt: "第一条回复\n<amber-split/>\n第二条补充"
        )
        XCTAssertEqual(assistantMsg.plainDisplayText(), "第一条回复\n\n第二条补充")

        let userMsg = UIMessage.companion.user(prompt: "原样保留 <amber-split/>")
        XCTAssertEqual(userMsg.plainDisplayText(), "原样保留 <amber-split/>")

        let proactiveEvent = MacGatewayCloudDialogueEvent(
            seq: 1,
            id: "evt-proactive-1",
            kind: .proactiveMessage,
            role: "assistant",
            text: "日程提醒\n<amber-split/>\n记得带伞",
            topicId: "topic-1",
            workItemId: nil,
            outcome: nil,
            soulRevision: nil
        )
        let card = CloudProactiveCardPresentation(event: proactiveEvent)
        XCTAssertFalse(card.bodyText.contains(ASSISTANT_BUBBLE_SPLIT_TAG))
        XCTAssertEqual(card.bodyText, "日程提醒\n\n记得带伞")
    }

    // MARK: - 3.0s Single-Line Inline Status Pacer

    func testInlineStatusPacerLeadingAndTrailing3SecondThrottleAndImmediateTerminalExit() {
        XCTAssertEqual(IOS_INLINE_STATUS_MIN_UPDATE_INTERVAL_SECONDS, 3.0)
        XCTAssertEqual(IOS_INLINE_STATUS_MIN_UPDATE_INTERVAL_MS, 3_000)

        var state = IOSInlineStatusPacerState()

        // 1. Leading edge: displays immediately at t=1000ms (0ms delay)
        state = state.reduceInput(active: true, rawStatus: "正在思考", nowMs: 1_000)
        XCTAssertTrue(state.isActive)
        XCTAssertEqual(state.displayedText, "正在思考")
        XCTAssertEqual(state.lastDisplayedAtMs, 1_000)
        XCTAssertNil(state.pendingText)
        XCTAssertNil(state.nextUpdateDelayMs(nowMs: 1_000))

        // 2. Rapid update at t=1400ms (< 3s): holds current text, queues latest pending
        state = state.reduceInput(active: true, rawStatus: "正在搜索网页", nowMs: 1_400)
        XCTAssertEqual(state.displayedText, "正在思考")
        XCTAssertEqual(state.pendingText, "正在搜索网页")
        XCTAssertEqual(state.nextUpdateDelayMs(nowMs: 1_400), 2_600)

        // 3. Another rapid update at t=2200ms: coalesces to latest without resetting dwell deadline
        state = state.reduceInput(active: true, rawStatus: "正在读取网页内容", nowMs: 2_200)
        XCTAssertEqual(state.displayedText, "正在思考")
        XCTAssertEqual(state.pendingText, "正在读取网页内容")
        XCTAssertEqual(state.lastDisplayedAtMs, 1_000)
        XCTAssertEqual(state.nextUpdateDelayMs(nowMs: 2_200), 1_800)

        // 4. Premature timer wake at t=3500ms (< 4000ms): does not commit early
        state = state.reduceTimerElapsed(nowMs: 3_500)
        XCTAssertEqual(state.displayedText, "正在思考")
        XCTAssertEqual(state.pendingText, "正在读取网页内容")

        // 5. Dwell window expires at t=4000ms: commits latest coalesced status
        state = state.reduceTimerElapsed(nowMs: 4_000)
        XCTAssertEqual(state.displayedText, "正在读取网页内容")
        XCTAssertNil(state.pendingText)
        XCTAssertEqual(state.lastDisplayedAtMs, 4_000)

        // 6. Oscillation back to displayed text cancels stale pending status
        state = state.reduceInput(active: true, rawStatus: "正在整理结果", nowMs: 4_500)
        XCTAssertEqual(state.pendingText, "正在整理结果")
        state = state.reduceInput(active: true, rawStatus: "正在读取网页内容", nowMs: 4_800)
        XCTAssertNil(state.pendingText)

        // 7. Mid-turn nil/blank holds current text and clears stale pending
        state = state.reduceInput(active: true, rawStatus: "正在汇总", nowMs: 5_000)
        XCTAssertEqual(state.pendingText, "正在汇总")
        state = state.reduceInput(active: true, rawStatus: "   ", nowMs: 5_200)
        XCTAssertEqual(state.displayedText, "正在读取网页内容")
        XCTAssertNil(state.pendingText)

        // 8. Terminal / error / stop (active = false): exits immediately regardless of 3s window
        state = state.reduceInput(active: true, rawStatus: "正在写入文件", nowMs: 5_500)
        XCTAssertEqual(state.pendingText, "正在写入文件")
        state = state.reduceInput(active: false, rawStatus: nil, nowMs: 5_600)
        XCTAssertFalse(state.isActive)
        XCTAssertNil(state.displayedText)
        XCTAssertNil(state.pendingText)
        XCTAssertNil(state.lastDisplayedAtMs)

        // 9. Next turn starts immediately without waiting on previous dwell clock
        state = state.reduceInput(active: true, rawStatus: "新一轮思考", nowMs: 5_700)
        XCTAssertEqual(state.displayedText, "新一轮思考")
        XCTAssertEqual(state.lastDisplayedAtMs, 5_700)
    }

    func testInlineStatusPacerObservableTimerDriverCommitsTrailingStatusAndResetsCleanly() async {
        var nowMs: Int64 = 10_000
        let pacer = IOSInlineStatusPacer(minIntervalMs: 40, clockMs: { nowMs })

        pacer.update(active: true, rawStatus: "阶段一")
        XCTAssertEqual(pacer.displayedText, "阶段一")

        nowMs += 10
        pacer.update(active: true, rawStatus: "阶段二")
        nowMs += 5
        pacer.update(active: true, rawStatus: "阶段三")
        XCTAssertEqual(pacer.displayedText, "阶段一", "Must dwell before switching")

        nowMs += 45
        try? await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(pacer.displayedText, "阶段三", "Trailing coalesced update must commit after dwell window")

        pacer.update(active: false, rawStatus: nil)
        XCTAssertNil(pacer.displayedText, "Inactive/terminal must exit immediately")
    }
}
