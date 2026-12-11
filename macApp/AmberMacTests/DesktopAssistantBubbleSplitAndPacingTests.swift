import Foundation
import XCTest
@testable import AmberMac

final class DesktopAssistantBubbleSplitAndPacingTests: XCTestCase {
    // MARK: - 1. Explicit Bubble Splitting & Guardrails

    func testWithoutExplicitTagStaysSingleBubbleAcrossBlankLinesHeadingsAndRules() {
        let reply = """
        ## 方案说明

        第一段正文。

        ---

        - 要点一
        - 要点二

        最后一段总结。
        """
        let bubbles = splitExplicitAssistantBubbles(text: reply)
        XCTAssertEqual(bubbles.count, 1)
        XCTAssertEqual(bubbles[0], reply.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    func testExplicitSplitTagSplitsOutsideFencesAndHandlesCaseAndSpacing() {
        let reply = """
        先把核心步骤发你，按这个顺序做就行。
        <amber-split/>
        对了，记得先备份一下配置。
        <AMBER-SPLIT />
        有需要再喊我！
        """
        XCTAssertEqual(
            splitExplicitAssistantBubbles(text: reply),
            [
                "先把核心步骤发你，按这个顺序做就行。",
                "对了，记得先备份一下配置。",
                "有需要再喊我！",
            ]
        )

        // Inline tag & CRLF line endings
        let crlfReply = "第一段 <amber-split> 第二段\r\n<amber-split/>\r\n第三段"
        XCTAssertEqual(
            splitExplicitAssistantBubbles(text: crlfReply),
            ["第一段", "第二段", "第三段"]
        )
        XCTAssertTrue(isStandaloneAssistantBubbleSplitLine("<amber-split/>"))
        XCTAssertTrue(isStandaloneAssistantBubbleSplitLine("<AMBER-SPLIT />"))
        XCTAssertFalse(isStandaloneAssistantBubbleSplitLine("前缀 <amber-split/>"))
    }

    func testSplitTagsInsideCodeFencesAndDisplayMathAreIgnored() {
        let reply = """
        代码示例：
        ```html
        第一行
        <amber-split/>
        第二行
        ```

        ~~~markdown
        <amber-split/>
        ~~~

        $$
        a + b
        <amber-split/>
        c + d
        $$

        $$x <amber-split/> y$$
        <amber-split/>
        顺带提醒一句，上面两个示例里的标记都在围栏内部。
        """
        let bubbles = splitExplicitAssistantBubbles(text: reply)
        XCTAssertEqual(bubbles.count, 2)
        XCTAssertTrue(bubbles[0].contains("```html\n第一行\n<amber-split/>\n第二行\n```"))
        XCTAssertTrue(bubbles[0].contains("~~~markdown\n<amber-split/>\n~~~"))
        XCTAssertTrue(bubbles[0].contains("$$\na + b\n<amber-split/>\nc + d\n$$"))
        XCTAssertTrue(bubbles[0].contains("$$x <amber-split/> y$$"))
        XCTAssertEqual(bubbles[1], "顺带提醒一句，上面两个示例里的标记都在围栏内部。")
    }

    func testGuardrailsDropStandaloneHorizontalRulesAndMergeStandaloneHeadings() {
        let reply = """
        ### 第一部分
        <amber-split/>
        正文内容一。
        <amber-split/>
        ---
        <amber-split/>
        ***
        <amber-split/>
        ## 尾注标题
        """
        XCTAssertEqual(
            splitExplicitAssistantBubbles(text: reply),
            ["### 第一部分\n\n正文内容一。\n\n## 尾注标题"]
        )

        let headingBeforeNext = """
        开场白
        <amber-split/>
        ## 顺便提醒
        <amber-split/>
        记得早点休息。
        """
        XCTAssertEqual(
            splitExplicitAssistantBubbles(text: headingBeforeNext),
            ["开场白", "## 顺便提醒\n\n记得早点休息。"]
        )
    }

    func testStreamingTailHidingProtectsMidSentenceLessThanAndIgnoresUnclosedFences() {
        // Incomplete tag prefixes hidden during streaming
        XCTAssertEqual(
            splitExplicitAssistantBubbles(text: "第一段\n<amber-sp", stripIncompleteStreamingTail: true),
            ["第一段"]
        )
        XCTAssertEqual(
            splitExplicitAssistantBubbles(text: "第一段\n<", stripIncompleteStreamingTail: true),
            ["第一段"]
        )
        XCTAssertEqual(
            splitExplicitAssistantBubbles(text: "第一段<a", stripIncompleteStreamingTail: true),
            ["第一段"]
        )
        XCTAssertEqual(
            splitExplicitAssistantBubbles(text: "<amber-sp", stripIncompleteStreamingTail: true),
            []
        )

        // Lone trailing '<' mid-sentence must NOT be stripped
        XCTAssertEqual(
            splitExplicitAssistantBubbles(text: "条件是 x <", stripIncompleteStreamingTail: true),
            ["条件是 x <"]
        )

        // Inside an unclosed fenced code block, incomplete tag prefix stays untouched
        let inCode = "```xml\n<amber-sp"
        XCTAssertEqual(
            splitExplicitAssistantBubbles(text: inCode, stripIncompleteStreamingTail: true),
            [inCode]
        )

        // Streaming -> settled consistency: bubble 0 stays identical as bubble 1 streams and completes
        let streamingTwo = "第一条气泡内容\n<amber-split/>\n第二条正在输入<am"
        let settledTwo = "第一条气泡内容\n<amber-split/>\n第二条正在输入完毕"
        let liveBubbles = splitExplicitAssistantBubbles(text: streamingTwo, stripIncompleteStreamingTail: true)
        let finalBubbles = splitExplicitAssistantBubbles(text: settledTwo, stripIncompleteStreamingTail: false)
        XCTAssertEqual(liveBubbles, ["第一条气泡内容", "第二条正在输入"])
        XCTAssertEqual(finalBubbles, ["第一条气泡内容", "第二条正在输入完毕"])
        XCTAssertEqual(liveBubbles[0], finalBubbles[0])
    }

    // MARK: - 2. Marker Stripping & Consumer Wiring

    func testStripAssistantBubbleSplitMarkersPreservesFencesAndExactNonTaggedText() {
        let noTag = "  普通回复，无标签  \n"
        XCTAssertEqual(stripAssistantBubbleSplitMarkers(text: noTag), noTag)

        let tagged = "第一段\n<amber-split/>\n第二段\n```txt\n<amber-split/>\n```"
        XCTAssertEqual(
            stripAssistantBubbleSplitMarkers(text: tagged),
            "第一段\n\n第二段\n```txt\n<amber-split/>\n```"
        )

        XCTAssertEqual(
            stripAssistantBubbleSplitMarkers(text: "第一段\n<amber-s", stripIncompleteStreamingTail: true),
            "第一段"
        )
    }

    @MainActor
    func testConsumersNeverLeakSplitTagInSummariesQuotesExportsFindBotsAndNotifications() async throws {
        let rawReply = "结论已整理好。\n<amber-split/>\n顺便帮你检查了日志。"
        let assistantMsg = DesktopMessage(role: .assistant, text: rawReply)
        let conversation = DesktopConversation(title: "分条测试", messages: [assistantMsg])

        // Message plainDisplayText (used by Copy / Share / Pin / Speech)
        XCTAssertEqual(assistantMsg.plainDisplayText, "结论已整理好。\n\n顺便帮你检查了日志。")
        XCTAssertFalse(assistantMsg.plainDisplayText.contains(ASSISTANT_BUBBLE_SPLIT_TAG))

        // Quote preview
        let quotePreview = DesktopReplyTo.sanitizedPreview(from: rawReply)
        XCTAssertEqual(quotePreview, "结论已整理好。 顺便帮你检查了日志。")
        XCTAssertFalse(quotePreview.contains("amber-split"))

        // Conversation list summary & search
        let summary = DesktopConversationPresentation.summary(for: conversation)
        XCTAssertEqual(summary, "结论已整理好。 顺便帮你检查了日志。")
        XCTAssertTrue(DesktopConversationPresentation.search([conversation], query: "amber-split").isEmpty)

        // Markdown export
        let exported = DesktopConversationExport.markdown(conversation)
        XCTAssertTrue(exported.contains("结论已整理好。\n\n顺便帮你检查了日志。"))
        XCTAssertFalse(exported.contains("amber-split"))

        // In-conversation find
        XCTAssertTrue(DesktopConversationFind.matches("amber-split", in: [assistantMsg]).isEmpty)
        XCTAssertEqual(DesktopConversationFind.matches("检查了日志", in: [assistantMsg]), [assistantMsg.id])

        // Specialist bot preview
        let botPreview = DesktopSpecialistBotStore.sanitizePreview(rawReply)
        XCTAssertEqual(botPreview, "结论已整理好。 顺便帮你检查了日志。")
        XCTAssertFalse(botPreview.contains("amber-split"))

        // Scheduled notification body
        let suite = "amber.split.notif.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let settings = DesktopSettings(defaults: defaults, credentials: DesktopMemoryCredentials())
        settings.notificationsEnabled = true
        let spy = SpyNotificationDelivery()
        let notifications = DesktopNotifications(settings: settings, delivery: spy)
        let record = DesktopScheduleRunRecord(
            id: UUID(),
            startedAt: Date(),
            finishedAt: Date(),
            status: .completed,
            conversationID: conversation.id,
            summary: rawReply
        )
        let sent = await notifications.notifySchedule(taskName: "巡检", record: record)
        XCTAssertTrue(sent)
        XCTAssertEqual(spy.lastBody, "结论已整理好。\n\n顺便帮你检查了日志。")
    }

    @MainActor
    func testRequestMessagesInjectsSplitPromptForMainAndSpecialistBot() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("amber-mac-split-prompt-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }

        let suite = "amber.split.prompt.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let settings = DesktopSettings(defaults: defaults, credentials: DesktopMemoryCredentials())
        var config = settings.selectedProvider!
        config.modelID = "test-model"
        try settings.saveProvider(config, apiKey: "test-key")

        let knowledge = DesktopKnowledgeStore(directory: dir.appendingPathComponent("knowledge", isDirectory: true))
        let soul = DesktopAgentSoulStore(knowledge: knowledge, directory: dir.appendingPathComponent("soul", isDirectory: true))
        let botStore = DesktopSpecialistBotStore(storageFile: dir.appendingPathComponent("bots.json"))
        let mainConv = DesktopConversation(title: "主对话", messages: [DesktopMessage(role: .user, text: "你好")])
        let workspace = DesktopWorkspace(
            settings: settings,
            storage: DesktopMemoryConversationStorage([mainConv]),
            provider: SplitPromptStubProvider(),
            initialConversations: [mainConv],
            knowledge: knowledge,
            agentSoul: soul,
            specialistBots: botStore
        )

        let mainReq = try workspace.requestMessages(mainConv.messages, conversationID: mainConv.id, configuration: config)
        let mainSystem = try XCTUnwrap(mainReq.first(where: { $0.role == .system })?.text)
        XCTAssertTrue(mainSystem.contains("<operating-guide>"))
        XCTAssertTrue(mainSystem.contains(ASSISTANT_BUBBLE_SPLIT_TAG))

        let bot = try workspace.createSpecialistBot(name: "日报助手", rolePrompt: "整理日报", selectImmediately: false)
        let botReq = try workspace.requestMessages(
            [DesktopMessage(role: .user, text: "写今天日报")],
            conversationID: bot.conversationID,
            configuration: config
        )
        let botSystem = try XCTUnwrap(botReq.first(where: { $0.role == .system })?.text)
        XCTAssertFalse(botSystem.contains("<operating-guide>"))

        // V1 rollback retains legacy ASSISTANT_BUBBLE_SPLIT_PROMPT for both sessions.
        let mainReqV1 = try workspace.requestMessages(mainConv.messages, conversationID: mainConv.id, configuration: config, rendererVersion: .v1)
        let botReqV1 = try workspace.requestMessages([DesktopMessage(role: .user, text: "写今天日报")], conversationID: bot.conversationID, configuration: config, rendererVersion: .v1)
        XCTAssertTrue(try XCTUnwrap(mainReqV1.first(where: { $0.role == .system })?.text).contains(ASSISTANT_BUBBLE_SPLIT_PROMPT))
        XCTAssertTrue(try XCTUnwrap(botReqV1.first(where: { $0.role == .system })?.text).contains(ASSISTANT_BUBBLE_SPLIT_PROMPT))
    }

    // MARK: - 3. Single-Line Inline Status 3s Leading+Trailing Pacing

    func testInlineStatusPacerStateLeadingCoalescingTrailingAndImmediateClear() {
        XCTAssertEqual(DESKTOP_INLINE_STATUS_MIN_UPDATE_INTERVAL_SECONDS, 3.0)
        XCTAssertEqual(DESKTOP_INLINE_STATUS_MIN_UPDATE_INTERVAL_MS, 3_000)

        var state = DesktopInlineStatusPacerState()

        // Leading edge: displays immediately at t = 1_000ms
        state = state.reduceInput(active: true, rawStatus: "正在搜索网页 · swift", fallbackStatus: "正在处理…", nowMs: 1_000)
        XCTAssertTrue(state.isActive)
        XCTAssertEqual(state.displayedText, "正在搜索网页 · swift")
        XCTAssertEqual(state.lastDisplayedAtMs, 1_000)
        XCTAssertNil(state.pendingText)
        XCTAssertNil(state.nextUpdateDelayMs(nowMs: 1_000))

        // Rapid burst within 3s coalesces without resetting deadline
        state = state.reduceInput(active: true, rawStatus: "正在读取网页 · apple.com", fallbackStatus: "正在处理…", nowMs: 1_600)
        XCTAssertEqual(state.displayedText, "正在搜索网页 · swift")
        XCTAssertEqual(state.pendingText, "正在读取网页 · apple.com")
        XCTAssertEqual(state.nextUpdateDelayMs(nowMs: 1_600), 2_400)

        state = state.reduceInput(active: true, rawStatus: "正在读取文件 · main.swift", fallbackStatus: "正在处理…", nowMs: 2_200)
        XCTAssertEqual(state.displayedText, "正在搜索网页 · swift")
        XCTAssertEqual(state.pendingText, "正在读取文件 · main.swift")
        XCTAssertEqual(state.lastDisplayedAtMs, 1_000)
        XCTAssertEqual(state.nextUpdateDelayMs(nowMs: 2_200), 1_800)

        // Early timer firing before 3s does not commit
        state = state.reduceTimerElapsed(nowMs: 3_500)
        XCTAssertEqual(state.displayedText, "正在搜索网页 · swift")
        XCTAssertEqual(state.pendingText, "正在读取文件 · main.swift")

        // At t = 4_000ms (3_000ms elapsed), trailing edge commits latest coalesced status
        state = state.reduceTimerElapsed(nowMs: 4_000)
        XCTAssertEqual(state.displayedText, "正在读取文件 · main.swift")
        XCTAssertEqual(state.lastDisplayedAtMs, 4_000)
        XCTAssertNil(state.pendingText)

        // Oscillating back to displayed status cancels pending update
        state = state.reduceInput(active: true, rawStatus: "正在整理回复", fallbackStatus: "正在处理…", nowMs: 4_500)
        XCTAssertEqual(state.pendingText, "正在整理回复")
        state = state.reduceInput(active: true, rawStatus: "正在读取文件 · main.swift", fallbackStatus: "正在处理…", nowMs: 4_900)
        XCTAssertNil(state.pendingText)
        XCTAssertNil(state.nextUpdateDelayMs(nowMs: 4_900))

        // Mid-turn nil holds current displayed status without regressing to fallback
        state = state.reduceInput(active: true, rawStatus: "正在运行命令", fallbackStatus: "正在处理…", nowMs: 5_000)
        XCTAssertEqual(state.pendingText, "正在运行命令")
        state = state.reduceInput(active: true, rawStatus: nil, fallbackStatus: "正在处理…", nowMs: 5_200)
        XCTAssertEqual(state.displayedText, "正在读取文件 · main.swift")
        XCTAssertNil(state.pendingText)

        // Terminal / stop clears immediately and resets dwell clock so next turn starts at 0ms
        state = state.reduceInput(active: false, rawStatus: nil, fallbackStatus: "正在处理…", nowMs: 5_300)
        XCTAssertFalse(state.isActive)
        XCTAssertNil(state.displayedText)
        XCTAssertNil(state.lastDisplayedAtMs)
        XCTAssertNil(state.pendingText)

        state = state.reduceInput(active: true, rawStatus: "新一轮状态", fallbackStatus: "正在处理…", nowMs: 5_350)
        XCTAssertEqual(state.displayedText, "新一轮状态")
        XCTAssertEqual(state.lastDisplayedAtMs, 5_350)
    }

    @MainActor
    func testInlineStatusPacerObservableDriverDeliversTrailingAndClearsOnStop() async throws {
        final class FakeClock { var nowMs: Int64 = 10_000 }
        let clock = FakeClock()
        let pacer = DesktopInlineStatusPacer(minIntervalMs: 80, clockMs: { clock.nowMs })

        pacer.update(active: true, rawStatus: "步骤 1")
        XCTAssertEqual(pacer.displayedText, "步骤 1")

        clock.nowMs += 20
        pacer.update(active: true, rawStatus: "步骤 2")
        clock.nowMs += 10
        pacer.update(active: true, rawStatus: "步骤 3")
        XCTAssertEqual(pacer.displayedText, "步骤 1")

        clock.nowMs += 80
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertEqual(pacer.displayedText, "步骤 3")

        // Immediate clear on terminal / stop
        clock.nowMs += 10
        pacer.update(active: true, rawStatus: "步骤 4")
        XCTAssertEqual(pacer.displayedText, "步骤 3")
        pacer.update(active: false, rawStatus: nil)
        XCTAssertNil(pacer.displayedText)

        // Cancelled timer must not resurrect stale pending text
        clock.nowMs += 120
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertNil(pacer.displayedText)
    }
}

@MainActor
private final class SpyNotificationDelivery: DesktopNotificationDelivery {
    var lastBody: String?
    func requestAuthorization() async throws -> Bool { true }
    func isAuthorized() async -> Bool { true }
    func send(identifier: String, title: String, body: String, userInfo: [String: String]) async throws {
        lastBody = body
    }
}

@MainActor
private final class SplitPromptStubProvider: DesktopTextProvider {
    func userMessage(id: UUID, text: String, attachments: [DesktopMessageAttachment]) throws -> DesktopMessage {
        DesktopMessage(id: id, role: .user, text: text)
    }

    func start(
        configuration: DesktopProviderConfiguration,
        apiKey: String,
        messages: [DesktopMessage],
        responseID: UUID
    ) throws -> DesktopGeneration {
        DesktopGeneration()
    }
}
