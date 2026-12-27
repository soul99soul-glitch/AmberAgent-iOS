import Combine
@preconcurrency import Shared
import SwiftUI
import XCTest
@testable import iosApp

@MainActor
final class ChatStreamingRevealPacerTests: XCTestCase {
    private final class Stream: ObservableObject {
        @Published var text: String
        @Published var isStreaming = true
        @Published var reduceMotion = false

        init(text: String) {
            self.text = text
        }
    }

    private struct Fixture: View {
        @ObservedObject var stream: Stream

        var body: some View {
            ChatStreamingRevealPacer(
                text: stream.text,
                isStreaming: stream.isStreaming,
                reduceMotion: stream.reduceMotion
            ) { revealedText in
                ChatAssistantMarkdownView(
                    markdown: revealedText,
                    isStreaming: stream.isStreaming,
                    hasEverStreamed: true
                )
            }
            .frame(width: 361)
            .fixedSize(horizontal: false, vertical: true)
            .padding(16)
            .frame(maxHeight: .infinity, alignment: .top)
        }
    }

    func testCompletedOpeningAckRevealsFullTextAfterLosingLiveRow() async throws {
        let text = "成，俺这就去跟太医院说一声。"
        let firstEight = String(text.prefix(8))
        var rendered = ""
        var pending = false
        func row(_ target: String, streaming: Bool, live: Bool) -> some View {
            ChatStreamingRevealPacer(text: target, isStreaming: streaming, reduceMotion: false,
                                     liveRenderingEnabled: live, initiallyRevealedUTF16Count: 8) { value, active in
                let _ = (rendered = value, pending = active)
                Text(verbatim: value)
            }
        }

        let host = UIHostingController(rootView: row(firstEight, streaming: true, live: true))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        try await pump(host: host, milliseconds: 64)
        host.rootView = row(text, streaming: true, live: false)
        try await pump(host: host, milliseconds: 64)
        XCTAssertEqual(rendered, firstEight)
        XCTAssertTrue(pending)
        host.rootView = row(text, streaming: false, live: false)
        try await pump(host: host, milliseconds: 64)
        XCTAssertEqual(rendered, text)
        XCTAssertFalse(pending)
    }

    func testTextAppendedAfterTableKeepsPacingThroughStreamCompletion() async throws {
        let table = """
        | 方案 | 说明 |
        | --- | --- |
        | A | 表格已经显示 |
        """
        let stream = Stream(text: table)
        let host = UIHostingController(rootView: Fixture(stream: stream))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 1_200)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }

        try await waitUntil(host: host) { self.tableScrollView(in: host.view) != nil }

        // A real provider may send a whole paragraph in one delta after its table.
        // The terminal event must drain this same paragraph at the original rate.
        let tail = "收尾正文：" + String(repeating: "表后正文继续按原速逐字显示，不能整段跳出。", count: 20) + "全文结束标记"
        stream.text = table + "\n\n" + tail
        try await pump(host: host, milliseconds: 300)

        let receivingText = paragraphText(in: host.view)
        XCTAssertTrue(receivingText.contains("收尾正文："), "表后普通正文必须开始显示")
        XCTAssertFalse(receivingText.contains("全文结束标记"), "检测到表格不能让后续正文绕过逐字节奏")

        stream.isStreaming = false
        try await pump(host: host, milliseconds: 200)
        let drainingText = paragraphText(in: host.view)
        XCTAssertGreaterThan(drainingText.count, receivingText.count, "网络流结束后继续按原节奏排空")
        XCTAssertFalse(drainingText.contains("全文结束标记"), "终态不能一次性刷出尚未显示的正文")

        try await waitUntil(host: host) { self.paragraphText(in: host.view).contains("全文结束标记") }
        XCTAssertEqual(paragraphText(in: host.view), tail, "收尾必须完整保留普通正文")
    }

    func testFinalSnapshotTextAfterTableDrainsAndRespectsReduceMotion() async throws {
        let introduction = "已经显示的介绍正文应保持稳定。"
        let table = """
        | 方案 | 说明 |
        | --- | --- |
        | A | 表格已经显示 |
        """
        let stream = Stream(text: introduction + "\n\n" + table)
        let host = UIHostingController(rootView: Fixture(stream: stream))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 1_200)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        try await waitUntil(host: host) { self.tableScrollView(in: host.view) != nil }

        let tail = "最终快照正文：" + String(repeating: "最终快照新增的尾文也需要逐字排空。", count: 20) + "最终快照结尾"
        stream.text += "\n\n" + tail
        stream.isStreaming = false
        try await pump(host: host, milliseconds: 300)

        let drainingText = paragraphText(in: host.view)
        XCTAssertTrue(drainingText.hasPrefix(introduction), "切换分块 pacing 不得重播稳定介绍正文")
        XCTAssertTrue(drainingText.contains("最终快照正文："))
        XCTAssertFalse(drainingText.contains("最终快照结尾"), "最终快照新出现的 text block 也必须排空")

        stream.reduceMotion = true
        try await pump(host: host, milliseconds: 150)
        XCTAssertEqual(paragraphText(in: host.view), introduction + tail, "减弱动画应立即给出完整内容")
    }

    func testFirstStreamingChunkContainingTableAndLongTailPacesTheTail() async throws {
        let table = """
        | 方案 | 说明 |
        | --- | --- |
        | A | 首个 chunk 即包含完整表格 |
        """
        let tail = "首块正文：" + String(repeating: "首个大块里的表后正文也必须逐字显示。", count: 20) + "首块结尾标记"
        let stream = Stream(text: table + "\n\n" + tail)
        let host = UIHostingController(rootView: Fixture(stream: stream))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 1_200)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        try await pump(host: host, milliseconds: 300)

        let receivingText = paragraphText(in: host.view)
        XCTAssertTrue(receivingText.contains("首块正文："))
        XCTAssertFalse(receivingText.contains("首块结尾标记"), "首快照中的 tail 不能误判成已经显示的正文")
    }

    func testPlainStreamingProseUsesDirectAppendInsteadOfPerTickMarkdownReparse() async throws {
        let initialPrefix = "直接追加验证："
        let prose = initialPrefix + String(repeating: "这是一段连续纯文本流式输出，期间没有任何块级或行内语法切换。", count: 20) + "收尾完成"
        let stream = Stream(text: initialPrefix)
        let host = UIHostingController(rootView: Fixture(stream: stream))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 1_200)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            ChatRenderProbe.enabled = false
            ChatRenderProbe.reset()
            window.isHidden = true
            window.rootViewController = nil
        }

        host.view.layoutIfNeeded()
        ChatRenderProbe.reset()
        ChatRenderProbe.enabled = true
        stream.text = prose
        try await pump(host: host, milliseconds: 480)
        stream.isStreaming = false
        try await waitUntil(host: host) { self.paragraphText(in: host.view).contains("收尾完成") }
        let counts = ChatRenderProbe.counts
        ChatRenderProbe.enabled = false

        XCTAssertEqual(paragraphText(in: host.view), prose)
        let ticks = counts["pacer-tick"]?.values.reduce(0, +) ?? 0
        let directAppends = counts["pacer-direct-append"]?.values.reduce(0, +) ?? 0
        let mdSchedules = counts["md-schedule"]?.values.reduce(0, +) ?? 0
        let metrics = "utf16=\(prose.utf16.count) pacer-direct-append=\(directAppends) pacer-tick=\(ticks) md-schedule=\(mdSchedules)"
        let attachment = XCTAttachment(string: metrics)
        attachment.name = "long-prose-pacer-counts"
        attachment.lifetime = .keepAlways
        add(attachment)
        print("[PERF-PACER] \(metrics)")
        XCTAssertGreaterThan(ticks, 20)
        XCTAssertGreaterThan(directAppends, ticks / 2, "纯文本吐字应主要由直接追加承载")
        XCTAssertLessThanOrEqual(mdSchedules, ticks / 3, "纯文本吐字仅在折行或收尾时同步前缀，不应每拍触发 Markdown 重解析（实际 md-schedule=\(mdSchedules), ticks=\(ticks)）")
    }

    func testDirectAppendReparsesInlineStrongAndParagraphBoundariesCleanly() async throws {
        let markdown = "前导纯文本连续吐字后遇到**加粗重点**继续纯文本。\n\n第二段继续平滑显示直到结尾标记。"
        let stream = Stream(text: markdown)
        let host = UIHostingController(rootView: Fixture(stream: stream))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 1_200)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }

        try await pump(host: host, milliseconds: 240)
        stream.isStreaming = false
        try await waitUntil(host: host) { self.paragraphText(in: host.view).contains("结尾标记。") }

        let expectedVisible = "前导纯文本连续吐字后遇到加粗重点继续纯文本。\n第二段继续平滑显示直到结尾标记。"
        XCTAssertEqual(paragraphText(in: host.view), expectedVisible)
    }

    func testReplyDeliveryModeDefaultsToLiveStreamingAndPersistsSegmentedSetting() {
        let defaults = UserDefaults.standard
        let key = IOSDisplayPreferenceKeys.replyDeliveryMode
        let previous = defaults.object(forKey: key)
        defer {
            if let previous {
                defaults.set(previous, forKey: key)
            } else {
                defaults.removeObject(forKey: key)
            }
            IOSChatRenderPreferences.shared.syncFromDefaults(defaults)
        }

        defaults.removeObject(forKey: key)
        IOSChatRenderPreferences.shared.syncFromDefaults(defaults)
        XCTAssertEqual(IOSChatReplyDeliveryMode.default, .liveStreaming)
        XCTAssertEqual(IOSChatRenderPreferences.shared.replyDeliveryMode, IOSChatReplyDeliveryMode.liveStreaming.rawValue)
        XCTAssertFalse(IOSChatRenderPreferences.shared.isSegmentedReplyDelivery, "默认必须保持实时流式")

        defaults.set(IOSChatReplyDeliveryMode.segmentedBlocks.rawValue, forKey: key)
        IOSChatRenderPreferences.shared.syncFromDefaults(defaults)
        XCTAssertEqual(defaults.string(forKey: key), IOSChatReplyDeliveryMode.segmentedBlocks.rawValue)
        XCTAssertEqual(IOSChatRenderPreferences.shared.replyDeliveryMode, IOSChatReplyDeliveryMode.segmentedBlocks.rawValue)
        XCTAssertTrue(IOSChatRenderPreferences.shared.isSegmentedReplyDelivery, "切换分段呈现后必须持久化并同步到渲染偏好")
    }

    func testSegmentedHoldsWholeBubbleUntilSplitOrCompletion() {
        let body = String(repeating: "长正文🙂\n\n", count: 500)
        let bubbles = [
            "# 标题\n\n说明：\n\n- 第一项\n\n- 第二项\n\n" + body,
            "下一条\n\n```swift\nlet a = 2\n```\n\n$$\nx = 1\n$$",
            "最后一条\n\n未闭合尾段"
        ]
        var source = ""
        var scanner = ChatSegmentedMarkdownCommitScanner()
        var shown = 0
        for (index, bubble) in bubbles.enumerated() {
            for line in bubble.split(separator: "\n", omittingEmptySubsequences: false) {
                source += line + "\n"
                XCTAssertEqual(scanner.committedUTF16Count(in: source, isStreaming: true), shown)
            }
            if index + 1 < bubbles.count {
                shown = source.trimmingCharacters(in: .newlines).utf16.count
                source += "<amber-split/>\n"
                XCTAssertEqual(scanner.committedUTF16Count(in: source, isStreaming: true), shown)
                XCTAssertEqual(ChatSegmentedMarkdownCommitPolicy.legacyFullScanCommittedUTF16CountForTesting(
                    in: source, isStreaming: true), shown)
            }
        }
        XCTAssertEqual(scanner.committedUTF16Count(in: source, isStreaming: false), source.utf16.count)
        XCTAssertEqual(ChatSegmentedMarkdownCommitPolicy.committedPrefix(in: source, isStreaming: false), source)
    }

    func testSegmentedIgnoresFencedSplitMarkersAndIncompleteLines() {
        for fence in ["```", "~~~", "$$"] {
            let body = fence + "\n" + String(repeating: "文", count: 200) + "\n\n<amber-split/>\n" + fence
            var scanner = ChatSegmentedMarkdownCommitScanner()
            var source = body
            for delta in ["\n\n", "<amber-sp", "lit/>", "\r", "\n", "下一段\n\n"] {
                source += delta
                let expected = source.contains("<amber-split/>\r\n") ? body.utf16.count : 0
                XCTAssertEqual(scanner.committedUTF16Count(in: source, isStreaming: true), expected)
                XCTAssertEqual(ChatSegmentedMarkdownCommitPolicy.legacyFullScanCommittedUTF16CountForTesting(
                    in: source, isStreaming: true), expected)
            }
        }
    }

    func testSegmentedDeliveryModeHoldsCompletedParagraphsAndFlushesFinalTextInView() async throws {
        let defaults = UserDefaults.standard
        let key = IOSDisplayPreferenceKeys.replyDeliveryMode
        let previous = defaults.object(forKey: key)
        defaults.set(IOSChatReplyDeliveryMode.segmentedBlocks.rawValue, forKey: key)
        IOSChatRenderPreferences.shared.syncFromDefaults(defaults)
        defer {
            if let previous {
                defaults.set(previous, forKey: key)
            } else {
                defaults.removeObject(forKey: key)
            }
            IOSChatRenderPreferences.shared.syncFromDefaults(defaults)
        }

        let stream = Stream(text: "第一段未完成前缀")
        let host = UIHostingController(rootView: Fixture(stream: stream))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 1_200)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }

        try await pump(host: host, milliseconds: 120)
        XCTAssertEqual(paragraphText(in: host.view), "", "分段呈现下未完成首段不得提前上屏")

        stream.text = "第一段完整落定。\n\n第二段半截"
        try await pump(host: host, milliseconds: 80)
        XCTAssertEqual(paragraphText(in: host.view), "", "短段落不应单独呈现")

        let first = String(repeating: "第一段完整落定。", count: 20)
        stream.text = first + "\n\n第二段正在生成但尚未闭合"
        try await pump(host: host, milliseconds: 100)
        XCTAssertEqual(paragraphText(in: host.view), "", "同一气泡的长段落也应等到收尾")

        let finalSource = first + "\n\n第二段正在生成但尚未闭合，现已收尾完成。"
        stream.text = finalSource
        stream.isStreaming = false
        try await waitUntil(host: host) { self.paragraphText(in: host.view).contains("现已收尾完成。") }
        XCTAssertEqual(
            paragraphText(in: host.view),
            first + "第二段正在生成但尚未闭合，现已收尾完成。",
            "结束 flush 后两段完整正文必须全部上屏且与源内容一致"
        )
    }

    func testSegmentedBubbleStaysHiddenUntilFirstRenderableBlockIsReadyAndSubsequentBlocksNeverFlashEmpty() async throws {
        let defaults = UserDefaults.standard
        let key = IOSDisplayPreferenceKeys.replyDeliveryMode
        let previous = defaults.object(forKey: key)
        defaults.set(IOSChatReplyDeliveryMode.segmentedBlocks.rawValue, forKey: key)
        IOSChatRenderPreferences.shared.syncFromDefaults(defaults)
        ChatSegmentedBubbleReadiness.shared.resetAllForTesting()
        ChatSegmentedBubbleReadiness.prewarmGateForTesting = nil
        defer {
            ChatSegmentedBubbleReadiness.prewarmGateForTesting = nil
            ChatSegmentedBubbleReadiness.shared.resetAllForTesting()
            if let previous {
                defaults.set(previous, forKey: key)
            } else {
                defaults.removeObject(forKey: key)
            }
            IOSChatRenderPreferences.shared.syncFromDefaults(defaults)
        }

        let userMsg = UIMessage.companion.user(prompt: "请分段回答")
        let initialAssistant = IOSChatForegroundFixtures.assistantText("第一段还在生成未闭合")
        let messageID = ChatMessageProjector.messageId(for: initialAssistant)

        // 1. 首段未闭合前：readiness 为 false，气泡标记为 awaitingSegmentedFirstBlock，单行进度行继续保留
        XCTAssertFalse(ChatSegmentedBubbleReadiness.shared.isReady(messageID: messageID))
        let initialProj = NativeTimelineProjector.build(
            messages: [userMsg, initialAssistant],
            event: .assistantStreamDelta,
            isGenerationActive: true
        )
        let initialEntry = try XCTUnwrap(initialProj.messageEntry(for: messageID))
        XCTAssertTrue(initialEntry.isAwaitingSegmentedFirstBlock, "首段完成 Markdown 排版前必须处于等待首块就绪状态")

        let slot = ChatAsyncTaskSlot(
            conversationId: nil,
            inputDigest: "seg-1",
            anchorUserMessageId: ChatMessageProjector.messageId(for: userMsg),
            phoneControlUserInitiated: false,
            providerSetting: IOSChatForegroundFixtures.makeProviderSetting(),
            params: IOSChatForegroundFixtures.makeParams(toolNames: []),
            toolExposureBridge: nil,
            recipeCatalogSnapshot: nil,
            baselineMessages: [userMsg]
        )
        slot.currentRoundAssistantMessageId = messageID
        let activity = ChatTimelineActivity(
            anchorMessageID: messageID,
            hasAssistant: true,
            presentation: .activity(kind: .generating, title: "正在回复", systemImage: "sparkles", tint: .amber),
            tool: nil,
            taskSlot: slot,
            plannedStages: [],
            stagePlanStartedUptime: nil,
            liveReasoningSummary: nil,
            tracksTaskLiveness: true,
            showsThought: false
        )
        XCTAssertTrue(
            activity.shouldDisplayBelow(initialEntry),
            "首段块尚未解析就绪前，单行任务状态行必须继续保留，不能提前消失留下空白"
        )

        // 2. 挂载真实视图，使用 prewarmGate 卡住首段异步 Markdown 解析，验证换气泡标记刚到达但尚未完成排版时绝不抢跑露空气泡
        let gateBox = SegmentedGateBox()
        ChatSegmentedBubbleReadiness.prewarmGateForTesting = {
            await gateBox.wait()
        }

        let stream = Stream(text: "第一段还在生成未闭合")
        let bubbleHost = UIHostingController(
            rootView: MessageBubbleView(
                message: initialAssistant,
                isGenerating: true,
                isChatGenerationActive: true,
                isLastMessage: true,
                hasEverStreamed: true
            )
            .frame(width: 345, alignment: .leading)
            .ignoresSafeArea()
        )
        bubbleHost.safeAreaRegions = []
        let host = UIHostingController(
            rootView: Fixture(stream: stream)
                .environment(\.markdownLayoutInvalidationID, messageID)
        )
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 1_200)
        window.rootViewController = host
        window.makeKeyAndVisible()
        let bubbleWindow = UIWindow(windowScene: scene)
        bubbleWindow.frame = CGRect(x: 0, y: 0, width: 393, height: 1_200)
        bubbleWindow.rootViewController = bubbleHost
        bubbleWindow.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            bubbleWindow.isHidden = true
            bubbleWindow.rootViewController = nil
        }

        try await pump(host: host, milliseconds: 80)
        bubbleHost.view.layoutIfNeeded()
        let waitingBubbleFittingHeight = bubbleHost.sizeThatFits(in: CGSize(width: 345, height: 1_200)).height
        XCTAssertEqual(waitingBubbleFittingHeight, 0, accuracy: 0.5, "首段块尚未解析就绪前，MessageBubbleView 容器布局高度必须保持为 0（不抢跑露空气泡或裸标题）")
        XCTAssertFalse(ChatSegmentedBubbleReadiness.shared.isReady(messageID: messageID))
        XCTAssertEqual(paragraphText(in: host.view), "")

        // 换气泡标记到达，但异步解析被 gate 挂起：此时 readiness 仍为 false，状态行仍保留，空气泡绝不提前入场
        let first = String(repeating: "第一段完整内容。", count: 20)
        let second = String(repeating: "第二段完整内容。", count: 35)
        stream.text = first + "\n<amber-split/>\n第二段半截"
        try await pump(host: host, milliseconds: 80)
        bubbleHost.view.layoutIfNeeded()
        XCTAssertEqual(
            bubbleHost.sizeThatFits(in: CGSize(width: 345, height: 1_200)).height,
            0,
            accuracy: 0.5,
            "仅换气泡标记到达 但 RenderableDocument 尚未解析完成时，MessageBubbleView 高度仍必须为 0"
        )
        XCTAssertFalse(
            ChatSegmentedBubbleReadiness.shared.isReady(messageID: messageID),
            "仅换气泡标记到达 但 RenderableDocument 尚未解析完成时，气泡不得提前标记为就绪"
        )
        XCTAssertTrue(initialEntry.isAwaitingSegmentedFirstBlock)
        XCTAssertTrue(activity.shouldDisplayBelow(initialEntry))
        XCTAssertEqual(paragraphText(in: host.view), "")

        // 3. 放行首段解析：readiness 与首段已排版正文在同一帧就绪，状态行同步退场
        await gateBox.open()
        ChatSegmentedBubbleReadiness.prewarmGateForTesting = nil
        try await waitUntil(host: host) {
            ChatSegmentedBubbleReadiness.shared.isReady(messageID: messageID)
        }
        host.view.layoutIfNeeded()
        bubbleHost.view.layoutIfNeeded()
        XCTAssertGreaterThan(
            bubbleHost.sizeThatFits(in: CGSize(width: 345, height: 1_200)).height,
            18,
            "首段块就绪同一帧，MessageBubbleView 容器与 ChatAgentName 同步展开为真实高度"
        )
        XCTAssertEqual(
            paragraphText(in: host.view),
            first,
            "气泡就绪的同一帧必须已经持有首段已排版正文，不得经过空气泡再闪出文字"
        )
        XCTAssertFalse(initialEntry.isAwaitingSegmentedFirstBlock)
        XCTAssertTrue(activity.shouldDisplayBelow(initialEntry), "首段已显示，第二段仍在缓冲")
        slot.lastUserVisibleProgressUptime = 100
        slot.lastActivityUptime = 100
        let firstStatus = activity.resolvedPresentation(at: 100).title
        XCTAssertEqual(activity.resolvedPresentation(at: 102.9).title, firstStatus)
        XCTAssertNotEqual(activity.resolvedPresentation(at: 106).title, firstStatus)
        XCTAssertEqual(activity.resolvedPresentation(at: 130).title, "等待响应")
        slot.lastActivityUptime = 131
        XCTAssertNotEqual(activity.resolvedPresentation(at: 132).title, "等待响应")

        // 4. 后续块预热：第二个换气泡标记到达且解析挂起期间，第一段已显示正文持续保留，绝不闪空或退回未排版原文
        let secondGate = SegmentedGateBox()
        ChatSegmentedBubbleReadiness.prewarmGateForTesting = {
            await secondGate.wait()
        }
        stream.text = first + "\n<amber-split/>\n" + second + "\n<amber-split/>\n第三段半截"
        try await pump(host: host, milliseconds: 80)
        XCTAssertEqual(
            paragraphText(in: host.view),
            first,
            "后续分段后台预热排版期间，已上屏的前序段落必须稳定保持，不得闪烁或插入空块"
        )
        await secondGate.open()
        ChatSegmentedBubbleReadiness.prewarmGateForTesting = nil
        try await waitUntil(host: host) {
            self.paragraphText(in: host.view).contains("第二段完整内容。")
        }
        let visible = paragraphText(in: host.view)
        XCTAssertTrue(visible.hasPrefix(first))
        XCTAssertTrue(visible.hasSuffix(second))
        XCTAssertFalse(visible.contains("第三段半截"))
        XCTAssertTrue(activity.shouldDisplayBelow(initialEntry, at: 132), "第三段缓冲时状态行仍在")
        let box = ChatTimelineActivityBox()
        box.update(activity)
        XCTAssertEqual(box.anchorMessageID, messageID)
        box.update(nil)
        XCTAssertNil(box.structuralKey)
        XCTAssertNil(box.activity)
    }

    func testLiveStreamingBubbleBottomEdgeStaysAnchoredDuringContinuousHeightGrowthRespectsUserScrollPauseAndSettlesCleanly() async throws {
        let defaults = UserDefaults.standard
        let key = IOSDisplayPreferenceKeys.replyDeliveryMode
        let previous = defaults.object(forKey: key)
        defaults.set(IOSChatReplyDeliveryMode.liveStreaming.rawValue, forKey: key)
        IOSChatRenderPreferences.shared.syncFromDefaults(defaults)
        defer {
            if let previous {
                defaults.set(previous, forKey: key)
            } else {
                defaults.removeObject(forKey: key)
            }
            IOSChatRenderPreferences.shared.syncFromDefaults(defaults)
        }

        let growth = ChatTimelineGrowth()
        let scrollDriver = NativeTimelineScrollDriver()
        let scrollView = UIScrollView(frame: CGRect(x: 0, y: 0, width: 393, height: 600))
        let contentContainer = UIView(frame: CGRect(x: 0, y: 0, width: 393, height: 650))
        scrollView.addSubview(contentContainer)
        scrollView.contentSize = CGSize(width: 393, height: 650)
        scrollView.contentOffset = CGPoint(x: 0, y: 50)

        let stream = Stream(text: "第一段初始内容，建立可滚动底部基线。")
        let host = UIHostingController(
            rootView: Fixture(stream: stream)
                .environment(\.chatTimelineGrowth, growth)
        )
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        window.rootViewController = host
        window.makeKeyAndVisible()
        window.addSubview(scrollView)
        defer {
            scrollDriver.invalidate()
            scrollView.removeFromSuperview()
            window.isHidden = true
            window.rootViewController = nil
        }

        growth.attachPresentationLayer(contentContainer.layer)
        growth.setEnabled(true)
        XCTAssertTrue(scrollDriver.attach(scrollView))
        scrollDriver.setAutomaticFollowEnabled(true)
        scrollDriver.setLayoutBottomPinEnabled(true)
        scrollDriver.submit(.explicitBottom(source: .button, animated: false, keyboardToken: nil))

        let bottomGap: CGFloat = 22
        try await waitUntil(host: host) {
            self.paragraphText(in: host.view).contains("建立可滚动底部基线")
        }
        var lastBubbleHeight = host.sizeThatFits(in: CGSize(width: 357, height: 10_000)).height
        let baseHistoryHeight: CGFloat = 580
        scrollView.contentSize = CGSize(width: 393, height: baseHistoryHeight + lastBubbleHeight + bottomGap)
        scrollDriver.syncBottomLockDuringLayoutIfNeeded()

        growth.onContentGrew = { [weak scrollDriver] _ in
            scrollDriver?.syncBottomLockDuringLayoutIfNeeded()
        }

        let initialBubbleBottomInViewport = (scrollView.contentSize.height - bottomGap) - scrollView.contentOffset.y
        XCTAssertEqual(initialBubbleBottomInViewport, 600 - bottomGap, accuracy: 0.5, "初始状态下活动气泡底边与输入框保持固定 22pt 间距")

        // 1. 连续多步流式增长（折行 + 跨段）：验证不产生向下图层位移（transform.m42 == 0），且气泡底边始终稳定钉在 600 - 22 = 578pt
        let steps = [
            "第一段初始内容，建立可滚动底部基线。继续补充第一段后续长句，触发多行折行与高度递增。",
            "第一段初始内容，建立可滚动底部基线。继续补充第一段后续长句，触发多行折行与高度递增。\n\n第二段新增架构说明：在流式更新期间保持底部留白恒定，所有新增行高在同一布局周期内转化为内容向上推进。",
            "第一段初始内容，建立可滚动底部基线。继续补充第一段后续长句，触发多行折行与高度递增。\n\n第二段新增架构说明：在流式更新期间保持底部留白恒定，所有新增行高在同一布局周期内转化为内容向上推进。同时避免对滚动容器附加向下的位移补间。",
            "第一段初始内容，建立可滚动底部基线。继续补充第一段后续长句，触发多行折行与高度递增。\n\n第二段新增架构说明：在流式更新期间保持底部留白恒定，所有新增行高在同一布局周期内转化为内容向上推进。同时避免对滚动容器附加向下的位移补间。\n\n第三段补充说明：核对手动上滑暂停与流式结束收口时的视口稳定性。"
        ]

        var cumulativeText = steps[0]
        for stepText in steps {
            cumulativeText = stepText
            stream.text = stepText
            try await pump(host: host, milliseconds: 96)
            let newBubbleHeight = host.sizeThatFits(in: CGSize(width: 357, height: 10_000)).height
            if newBubbleHeight > lastBubbleHeight {
                let delta = newBubbleHeight - lastBubbleHeight
                lastBubbleHeight = newBubbleHeight
                scrollView.contentSize = CGSize(width: 393, height: baseHistoryHeight + newBubbleHeight + bottomGap)
                growth.contentGrew(by: delta)
            }
            let layerTranslationY = contentContainer.layer.presentation()?.transform.m42 ?? contentContainer.layer.transform.m42
            XCTAssertEqual(
                layerTranslationY,
                0,
                accuracy: 0.01,
                "内容增长时不得对滚动容器施加向下的 transform.translation.y 把气泡底边推进输入框"
            )
            let bubbleBottomInViewport = (scrollView.contentSize.height - bottomGap) - scrollView.contentOffset.y
            XCTAssertEqual(
                bubbleBottomInViewport,
                600 - bottomGap,
                accuracy: 0.5,
                "跟随底部期间，每次行高/段高增长都必须在同一布局 pass 同步上推 offset，保持气泡底边间距恒定"
            )
            XCTAssertEqual(scrollDriver.distanceToBottomNow() ?? -1, 0, accuracy: 0.5)
        }

        // 2. 用户手动上滑离开底部：暂停自动跟随，后续流式增长不得强拉用户回到底部
        let manualPinnedOffsetY = max(0, scrollView.contentOffset.y - 160)
        scrollView.contentOffset.y = manualPinnedOffsetY
        scrollDriver.setLayoutBottomPinEnabled(false)
        growth.setEnabled(false)
        scrollDriver.submit(.userDragBegan)

        let pausedStepText = cumulativeText + "\n\n第四段在用户上滑阅读历史期间继续生成，不应把视口强行拉回底部。"
        stream.text = pausedStepText
        try await pump(host: host, milliseconds: 96)
        let pausedBubbleHeight = host.sizeThatFits(in: CGSize(width: 357, height: 10_000)).height
        scrollView.contentSize = CGSize(width: 393, height: baseHistoryHeight + pausedBubbleHeight + bottomGap)
        scrollDriver.handleLayoutMetricsChanged()
        XCTAssertEqual(
            scrollView.contentOffset.y,
            manualPinnedOffsetY,
            accuracy: 0.5,
            "用户手动上滑离开底部后，流式增长不得强迫视口跳回底部"
        )

        // 3. 用户回到底部 + Reduce Motion + 流式结束：底边间距依然稳定且正文完整不丢失
        stream.reduceMotion = true
        scrollDriver.setLayoutBottomPinEnabled(true)
        scrollDriver.submit(.userDragEnded(isAtBottom: true))
        scrollDriver.syncBottomLockDuringLayoutIfNeeded()
        stream.isStreaming = false
        scrollDriver.submit(.generationTerminated)
        try await waitUntil(host: host) {
            self.paragraphText(in: host.view).contains("第四段在用户上滑阅读历史期间继续生成")
        }
        let finalBubbleHeight = host.sizeThatFits(in: CGSize(width: 357, height: 10_000)).height
        scrollView.contentSize = CGSize(width: 393, height: baseHistoryHeight + finalBubbleHeight + bottomGap)
        scrollDriver.syncBottomLockDuringLayoutIfNeeded()
        let finalBubbleBottomInViewport = (scrollView.contentSize.height - bottomGap) - scrollView.contentOffset.y
        XCTAssertEqual(finalBubbleBottomInViewport, 600 - bottomGap, accuracy: 0.5)
        XCTAssertTrue(paragraphText(in: host.view).contains("核对手动上滑暂停与流式结束收口时的视口稳定性"))
        XCTAssertTrue(paragraphText(in: host.view).contains("第四段在用户上滑阅读历史期间继续生成"))
    }

    func testLiveEntranceStateMachineNeverTruncatesAndPlaceholderSafetyGuardsMarkdownSyntax() {
        // 1. Once claimed (`.hidden`) or `.animating`, flipping `isLive` to `false` never truncates.
        XCTAssertTrue(ChatLiveEntranceStateMachine.isVisuallyHidden(phase: .pending, isLive: true, alreadyRevealed: false))
        XCTAssertFalse(ChatLiveEntranceStateMachine.isVisuallyHidden(phase: .pending, isLive: true, alreadyRevealed: true))
        XCTAssertFalse(ChatLiveEntranceStateMachine.isVisuallyHidden(phase: .pending, isLive: false, alreadyRevealed: false))
        XCTAssertTrue(ChatLiveEntranceStateMachine.isVisuallyHidden(phase: .pending, isLive: false, alreadyRevealed: false, armedLive: true))
        XCTAssertFalse(ChatLiveEntranceStateMachine.isVisuallyHidden(phase: .pending, isLive: false, alreadyRevealed: true, armedLive: true))
        XCTAssertTrue(ChatLiveEntranceStateMachine.isVisuallyHidden(phase: .hidden, isLive: false, alreadyRevealed: true))
        XCTAssertFalse(ChatLiveEntranceStateMachine.isVisuallyHidden(phase: .animating, isLive: false, alreadyRevealed: true))

        // 2. Plain prose allows immediate placeholder; Markdown syntax holds placeholder to prevent mid-fade jump.
        XCTAssertTrue(ChatStableStreamingMarkdownControllerTestSupport.isPlainTextSafeForPlaceholder("你好，这是一个普通的回复句子。"))
        XCTAssertTrue(ChatStableStreamingMarkdownControllerTestSupport.isPlainTextSafeForPlaceholder("C# 里，2 > 1。"))
        XCTAssertFalse(ChatStableStreamingMarkdownControllerTestSupport.isPlainTextSafeForPlaceholder("## 方案总结"))
        XCTAssertFalse(ChatStableStreamingMarkdownControllerTestSupport.isPlainTextSafeForPlaceholder("**加粗重点**开头的回复"))
        XCTAssertFalse(ChatStableStreamingMarkdownControllerTestSupport.isPlainTextSafeForPlaceholder("- 列表第一项"))
        XCTAssertFalse(ChatStableStreamingMarkdownControllerTestSupport.isPlainTextSafeForPlaceholder("1. 有序列表"))
        XCTAssertFalse(ChatStableStreamingMarkdownControllerTestSupport.isPlainTextSafeForPlaceholder("> 引用内容"))
        XCTAssertFalse(ChatStableStreamingMarkdownControllerTestSupport.isPlainTextSafeForPlaceholder("标题\n---"))
        XCTAssertFalse(ChatStableStreamingMarkdownControllerTestSupport.isPlainTextSafeForPlaceholder("使用 `swift test` 验证"))
    }

    func testShortSingleParagraphSegmentedReplySynchronizesHeaderCardAndSettlesWithoutReplay() async throws {
        let defaults = UserDefaults.standard
        let key = IOSDisplayPreferenceKeys.replyDeliveryMode
        let previous = defaults.object(forKey: key)
        defaults.set(IOSChatReplyDeliveryMode.segmentedBlocks.rawValue, forKey: key)
        IOSChatRenderPreferences.shared.syncFromDefaults(defaults)
        ChatSegmentedBubbleReadiness.shared.resetAllForTesting()
        ChatSegmentedBubbleReadiness.prewarmGateForTesting = nil
        ChatLiveEntranceRegistry.resetForTesting()
        defer {
            ChatSegmentedBubbleReadiness.prewarmGateForTesting = nil
            ChatSegmentedBubbleReadiness.shared.resetAllForTesting()
            ChatLiveEntranceRegistry.resetForTesting()
            if let previous {
                defaults.set(previous, forKey: key)
            } else {
                defaults.removeObject(forKey: key)
            }
            IOSChatRenderPreferences.shared.syncFromDefaults(defaults)
        }

        final class BubbleState: ObservableObject {
            @Published var message: UIMessage
            @Published var isGenerating: Bool

            init(message: UIMessage, isGenerating: Bool) {
                self.message = message
                self.isGenerating = isGenerating
            }
        }

        struct BubbleHarness: View {
            @ObservedObject var state: BubbleState
            let growth = ChatTimelineGrowth()
            var body: some View {
                MessageBubbleView(
                    message: state.message,
                    isGenerating: state.isGenerating,
                    isChatGenerationActive: state.isGenerating,
                    isLastMessage: true,
                    hasEverStreamed: true
                )
                .frame(width: 345, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .environment(\.chatTimelineGrowth, growth)
                .environment(\.scenePhase, .active)
                .id(state.message.id.toHexDashString())
            }
        }

        let id = KotlinUuid.companion.random()
        let messageHexID = id.toHexDashString()
        let streamingMsg = UIMessage(
            id: id,
            role: MessageRole.assistant,
            parts: [UIMessagePart.Text(text: "好的，已帮你整理完毕。", metadata: nil)],
            annotations: [],
            createdAt: chatNowLocalDateTime(),
            finishedAt: nil,
            modelId: nil,
            usage: nil,
            translation: nil
        )
        let state = BubbleState(message: streamingMsg, isGenerating: true)
        let host = UIHostingController(rootView: BubbleHarness(state: state))
        host.safeAreaRegions = []
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }

        // 1. While streaming a single short paragraph without `\n\n`, bubble waits cleanly at height 0.
        try await pump(host: host, milliseconds: 80)
        XCTAssertFalse(ChatSegmentedBubbleReadiness.shared.isReady(messageID: messageHexID))
        XCTAssertEqual(host.sizeThatFits(in: CGSize(width: 345, height: 800)).height, 0, accuracy: 0.5)

        // 2. Stream completes immediately: header + card both claim their unified entrance synchronously once parsed.
        state.message = UIMessage(
            id: id,
            role: MessageRole.assistant,
            parts: [UIMessagePart.Text(text: "好的，已帮你整理完毕。", metadata: nil)],
            annotations: [],
            createdAt: chatNowLocalDateTime(),
            finishedAt: chatNowLocalDateTime(),
            modelId: nil,
            usage: nil,
            translation: nil
        )
        state.isGenerating = false
        try await waitUntil(host: host) {
            ChatSegmentedBubbleReadiness.shared.isReady(messageID: messageHexID)
                && self.paragraphText(in: host.view).contains("好的，已帮你整理完毕。")
        }
        try await pump(host: host, milliseconds: 80)

        let headerKey = "\(messageHexID):segmented-header"
        let cardKey = "\(id):text:0:segmented-card:0"
        XCTAssertTrue(ChatLiveEntranceRegistry.hasRevealed(headerKey), "短单段分段回复结束瞬间标题也必须走统一入场，不能硬弹")
        XCTAssertTrue(ChatLiveEntranceRegistry.hasRevealed(cardKey), "短单段分段回复卡片必须同步入场")
        XCTAssertGreaterThan(host.sizeThatFits(in: CGSize(width: 345, height: 800)).height, 24)
        // Re-claiming must return false so scroll reuse never replays.
        XCTAssertFalse(ChatLiveEntranceRegistry.claim(headerKey))
        XCTAssertFalse(ChatLiveEntranceRegistry.claim(cardKey))

        // A later explicit bubble must wait for its own layout even when the
        // first bubble and the message header have already appeared.
        let splitID = KotlinUuid.companion.random()
        func splitMessage(_ text: String) -> UIMessage {
            UIMessage(
                id: splitID, role: MessageRole.assistant,
                parts: [UIMessagePart.Text(text: text, metadata: nil)],
                annotations: [], createdAt: chatNowLocalDateTime(), finishedAt: nil,
                modelId: nil, usage: nil, translation: nil
            )
        }
        let firstBubble = "第一张气泡。\n\n<amber-split/>\n\n"
        state.message = splitMessage(firstBubble)
        state.isGenerating = true
        let firstKey = "\(splitID):text:0:segmented-card:0"
        let secondKey = "\(splitID):text:0:segmented-card:1"
        try await waitUntil(host: host) { ChatLiveEntranceRegistry.hasRevealed(firstKey) }
        let secondParseGate = SegmentedGateBox()
        defer { Task { await secondParseGate.open() } }
        ChatSegmentedBubbleReadiness.prewarmGateForTesting = { await secondParseGate.wait() }
        let secondBody = String(repeating: "这里是第二张的正文。", count: 16)
        state.message = splitMessage(firstBubble + "## 第二张气泡\n\n" + secondBody + "\n<amber-split/>\n未闭合的尾段")
        try await pump(host: host, milliseconds: 100)
        XCTAssertFalse(ChatLiveEntranceRegistry.hasRevealed(secondKey))
        await secondParseGate.open()
        try await waitUntil(host: host) { ChatLiveEntranceRegistry.hasRevealed(secondKey) }
    }

    func testLiveStreamingShortMarkdownOpeningBubbleMarksCardReadyAndClaimsEntranceOnQuickFinish() async throws {
        let defaults = UserDefaults.standard
        let key = IOSDisplayPreferenceKeys.replyDeliveryMode
        let previous = defaults.object(forKey: key)
        defaults.set(IOSChatReplyDeliveryMode.liveStreaming.rawValue, forKey: key)
        IOSChatRenderPreferences.shared.syncFromDefaults(defaults)
        ChatSegmentedBubbleReadiness.shared.resetAllForTesting()
        ChatLiveEntranceRegistry.resetForTesting()
        defer {
            ChatSegmentedBubbleReadiness.shared.resetAllForTesting()
            ChatLiveEntranceRegistry.resetForTesting()
            if let previous {
                defaults.set(previous, forKey: key)
            } else {
                defaults.removeObject(forKey: key)
            }
            IOSChatRenderPreferences.shared.syncFromDefaults(defaults)
        }

        final class BubbleState: ObservableObject {
            @Published var message: UIMessage
            @Published var isGenerating: Bool
            init(message: UIMessage, isGenerating: Bool) {
                self.message = message
                self.isGenerating = isGenerating
            }
        }

        struct BubbleHarness: View {
            @ObservedObject var state: BubbleState
            let growth = ChatTimelineGrowth()
            var body: some View {
                MessageBubbleView(
                    message: state.message,
                    isGenerating: state.isGenerating,
                    isChatGenerationActive: state.isGenerating,
                    isLastMessage: true,
                    hasEverStreamed: true
                )
                .frame(width: 345, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .environment(\.chatTimelineGrowth, growth)
                .environment(\.scenePhase, .active)
                .id(state.message.id.toHexDashString())
            }
        }

        let id = KotlinUuid.companion.random()
        let msg = UIMessage(
            id: id,
            role: MessageRole.assistant,
            parts: [UIMessagePart.Text(text: "**已完成**，请查看。", metadata: nil)],
            annotations: [],
            createdAt: chatNowLocalDateTime(),
            finishedAt: nil,
            modelId: nil,
            usage: nil,
            translation: nil
        )
        let state = BubbleState(message: msg, isGenerating: true)
        let host = UIHostingController(rootView: BubbleHarness(state: state))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }

        host.view.layoutIfNeeded()
        // End generation quickly before layout finishes to verify latched armedLive + direct markCardReady.
        state.isGenerating = false
        let entranceKey = "\(id):text:0:bubble:0"
        try await waitUntil(host: host) {
            ChatSegmentedBubbleReadiness.shared.isCardReady(entranceKey)
                && ChatLiveEntranceRegistry.hasRevealed(entranceKey)
        }
        try await waitUntil(host: host) {
            self.paragraphText(in: host.view).contains("已完成")
        }
        XCTAssertTrue(self.paragraphText(in: host.view).contains("已完成"))
    }

    func testSegmentedOpeningAckLosingIsLastMessageStillTriggersOneShotEntranceAndNeverReplays() async throws {
        let defaults = UserDefaults.standard
        let key = IOSDisplayPreferenceKeys.replyDeliveryMode
        let previous = defaults.object(forKey: key)
        defaults.set(IOSChatReplyDeliveryMode.segmentedBlocks.rawValue, forKey: key)
        IOSChatRenderPreferences.shared.syncFromDefaults(defaults)
        ChatSegmentedBubbleReadiness.shared.resetAllForTesting()
        ChatSegmentedBubbleReadiness.prewarmGateForTesting = nil
        ChatLiveEntranceRegistry.resetForTesting()
        defer {
            ChatSegmentedBubbleReadiness.prewarmGateForTesting = nil
            ChatSegmentedBubbleReadiness.shared.resetAllForTesting()
            ChatLiveEntranceRegistry.resetForTesting()
            if let previous {
                defaults.set(previous, forKey: key)
            } else {
                defaults.removeObject(forKey: key)
            }
            IOSChatRenderPreferences.shared.syncFromDefaults(defaults)
        }

        final class AckBubbleState: ObservableObject {
            @Published var message: UIMessage
            @Published var isGenerating: Bool
            @Published var isLastMessage: Bool
            @Published var hasEverStreamed: Bool
            @Published var liveMarkdownRenderingEnabled: Bool

            init(
                message: UIMessage,
                isGenerating: Bool,
                isLastMessage: Bool,
                hasEverStreamed: Bool,
                liveMarkdownRenderingEnabled: Bool
            ) {
                self.message = message
                self.isGenerating = isGenerating
                self.isLastMessage = isLastMessage
                self.hasEverStreamed = hasEverStreamed
                self.liveMarkdownRenderingEnabled = liveMarkdownRenderingEnabled
            }
        }

        struct AckBubbleHarness: View {
            @ObservedObject var state: AckBubbleState
            let growth = ChatTimelineGrowth()
            var body: some View {
                MessageBubbleView(
                    message: state.message,
                    isGenerating: state.isGenerating,
                    isChatGenerationActive: true,
                    isLastMessage: state.isLastMessage,
                    hasEverStreamed: state.hasEverStreamed,
                    liveMarkdownRenderingEnabled: state.liveMarkdownRenderingEnabled
                )
                .frame(width: 345, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .environment(\.chatTimelineGrowth, growth)
                .environment(\.scenePhase, .active)
                .id(state.message.id.toHexDashString())
            }
        }

        let ackID = KotlinUuid.companion.random()
        let ackHexID = ackID.toHexDashString()
        let ackMessage = UIMessage(
            id: ackID,
            role: MessageRole.assistant,
            parts: [UIMessagePart.Text(text: "我去看一下。", metadata: nil)],
            annotations: [],
            createdAt: chatNowLocalDateTime(),
            finishedAt: nil,
            modelId: nil,
            usage: nil,
            translation: nil
        )
        let state = AckBubbleState(
            message: ackMessage,
            isGenerating: true,
            isLastMessage: true,
            hasEverStreamed: true,
            liveMarkdownRenderingEnabled: true
        )
        let host = UIHostingController(rootView: AckBubbleHarness(state: state))
        host.safeAreaRegions = []
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }

        // 1. Streaming single-sentence opening ack without split marker stays uncommitted.
        try await waitUntil(host: host) {
            ChatSegmentedBubbleReadiness.shared.isSegmentedPacingActive(messageID: ackHexID)
        }
        let headerKey = "\(ackHexID):segmented-header"
        let cardKey = "\(ackID):text:0:segmented-card:0"
        XCTAssertFalse(ChatLiveEntranceRegistry.hasRevealed(cardKey))
        XCTAssertFalse(ChatLiveEntranceRegistry.hasRevealed(headerKey))
        XCTAssertEqual(host.sizeThatFits(in: CGSize(width: 345, height: 800)).height, 0, accuracy: 0.5)

        // 2. Next tool/assistant message pushes this opening ack off the tail (`isLastMessage = false`,
        // `isGenerating = false`, `liveMarkdownRenderingEnabled = false`). It must still play one-shot entrance.
        state.isGenerating = false
        state.isLastMessage = false
        state.liveMarkdownRenderingEnabled = false
        try await waitUntil(host: host) {
            ChatLiveEntranceRegistry.hasRevealed(cardKey)
                && ChatLiveEntranceRegistry.hasRevealed(headerKey)
                && host.sizeThatFits(in: CGSize(width: 345, height: 800)).height > 24
        }
        XCTAssertFalse(ChatLiveEntranceRegistry.claim(cardKey), "开场白气泡已播过一次入场，不能再次被认领重播")
        XCTAssertFalse(ChatLiveEntranceRegistry.claim(headerKey), "开场白标题已播过一次入场，不能再次被认领重播")

        // 3. Same-message tool part appended after opening ack text also flushes and claims entrance immediately.
        let sameMsgID = KotlinUuid.companion.random()
        let sameMsgHexID = sameMsgID.toHexDashString()
        let sameMsgCardKey = "\(sameMsgID):text:0:segmented-card:0"
        state.message = UIMessage(
            id: sameMsgID,
            role: MessageRole.assistant,
            parts: [UIMessagePart.Text(text: "我先帮你查一下。", metadata: nil)],
            annotations: [],
            createdAt: chatNowLocalDateTime(),
            finishedAt: nil,
            modelId: nil,
            usage: nil,
            translation: nil
        )
        state.isGenerating = true
        state.isLastMessage = true
        state.hasEverStreamed = true
        state.liveMarkdownRenderingEnabled = true
        try await waitUntil(host: host) {
            ChatSegmentedBubbleReadiness.shared.isSegmentedPacingActive(messageID: sameMsgHexID)
        }
        XCTAssertFalse(ChatLiveEntranceRegistry.hasRevealed(sameMsgCardKey))
        state.message = UIMessage(
            id: sameMsgID,
            role: MessageRole.assistant,
            parts: [
                UIMessagePart.Text(text: "我先帮你查一下。", metadata: nil),
                UIMessagePart.Tool(
                    toolCallId: "tc-ack-1",
                    toolName: "search_web",
                    input: "{}",
                    output: [],
                    approvalState: ToolApprovalState.Auto.shared,
                    streamIndex: nil,
                    metadata: nil
                )
            ],
            annotations: [],
            createdAt: chatNowLocalDateTime(),
            finishedAt: nil,
            modelId: nil,
            usage: nil,
            translation: nil
        )
        try await waitUntil(host: host) {
            ChatLiveEntranceRegistry.hasRevealed(sameMsgCardKey)
                && ChatSegmentedBubbleReadiness.shared.isReady(messageID: sameMsgHexID)
        }

        // 4. Historical message (`hasEverStreamed = false`) must never trigger entrance.
        let historyID = KotlinUuid.companion.random()
        let historyHexID = historyID.toHexDashString()
        let historyCardKey = "\(historyID):text:0:segmented-card:0"
        let historyHeaderKey = "\(historyHexID):segmented-header"
        state.message = UIMessage(
            id: historyID,
            role: MessageRole.assistant,
            parts: [UIMessagePart.Text(text: "这是一条历史消息。", metadata: nil)],
            annotations: [],
            createdAt: chatNowLocalDateTime(),
            finishedAt: chatNowLocalDateTime(),
            modelId: nil,
            usage: nil,
            translation: nil
        )
        state.isGenerating = false
        state.isLastMessage = false
        state.hasEverStreamed = false
        state.liveMarkdownRenderingEnabled = true
        try await waitUntil(host: host) {
            host.sizeThatFits(in: CGSize(width: 345, height: 800)).height > 24
        }
        XCTAssertFalse(ChatLiveEntranceRegistry.hasRevealed(historyCardKey), "历史消息绝不能触发淡入动画")
        XCTAssertFalse(ChatLiveEntranceRegistry.hasRevealed(historyHeaderKey), "历史消息标题绝不能触发淡入动画")
    }

    func testLiveStreamingFastOpeningAckMountedAfterLosingIsLastMessageTriggersOneShotEntranceWithoutHistoryReplay() async throws {
        let defaults = UserDefaults.standard
        let key = IOSDisplayPreferenceKeys.replyDeliveryMode
        let previous = defaults.object(forKey: key)
        defaults.set(IOSChatReplyDeliveryMode.liveStreaming.rawValue, forKey: key)
        IOSChatRenderPreferences.shared.syncFromDefaults(defaults)
        ChatSegmentedBubbleReadiness.shared.resetAllForTesting()
        ChatLiveEntranceRegistry.resetForTesting()
        defer {
            ChatSegmentedBubbleReadiness.shared.resetAllForTesting()
            ChatLiveEntranceRegistry.resetForTesting()
            if let previous {
                defaults.set(previous, forKey: key)
            } else {
                defaults.removeObject(forKey: key)
            }
            IOSChatRenderPreferences.shared.syncFromDefaults(defaults)
        }

        let ackID = KotlinUuid.companion.random()
        let ackBubbleKey = "\(ackID):text:0:bubble:0"
        let ackSegmentedKey = "\(ackID):text:0:segmented-card:0"
        let ackMsg = UIMessage(
            id: ackID,
            role: MessageRole.assistant,
            parts: [UIMessagePart.Text(text: "好的，我马上去看一下。", metadata: nil)],
            annotations: [],
            createdAt: chatNowLocalDateTime(),
            finishedAt: chatNowLocalDateTime(),
            modelId: nil,
            usage: nil,
            translation: nil
        )

        let historyID = KotlinUuid.companion.random()
        let historyBubbleKey = "\(historyID):text:0:bubble:0"
        let historyMsg = UIMessage(
            id: historyID,
            role: MessageRole.assistant,
            parts: [UIMessagePart.Text(text: "之前的历史回复。", metadata: nil)],
            annotations: [],
            createdAt: chatNowLocalDateTime(),
            finishedAt: chatNowLocalDateTime(),
            modelId: nil,
            usage: nil,
            translation: nil
        )

        let host = UIHostingController(rootView: VStack(alignment: .leading, spacing: 12) {
            MessageBubbleView(
                message: historyMsg,
                isGenerating: false,
                isChatGenerationActive: true,
                isLastMessage: false,
                hasEverStreamed: false,
                liveMarkdownRenderingEnabled: true
            )
            MessageBubbleView(
                message: ackMsg,
                isGenerating: false,
                isChatGenerationActive: true,
                isLastMessage: false,
                hasEverStreamed: true,
                liveMarkdownRenderingEnabled: false
            )
        }
        .frame(width: 345, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .environment(\.scenePhase, .active))

        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }

        try await waitUntil(host: host) {
            ChatLiveEntranceRegistry.hasRevealed(ackBubbleKey)
        }
        XCTAssertFalse(ChatLiveEntranceRegistry.hasRevealed(historyBubbleKey), "非分段模式历史消息不得触发淡入")
        XCTAssertFalse(ChatLiveEntranceRegistry.claim(ackBubbleKey), "非分段模式开场白气泡只应播一次淡入")

        // Switching delivery mode mid-session and remounting must not replay an already-revealed bubble.
        defaults.set(IOSChatReplyDeliveryMode.segmentedBlocks.rawValue, forKey: key)
        IOSChatRenderPreferences.shared.syncFromDefaults(defaults)
        let remountHost = UIHostingController(rootView: VStack(alignment: .leading, spacing: 12) {
            MessageBubbleView(
                message: ackMsg,
                isGenerating: false,
                isChatGenerationActive: false,
                isLastMessage: false,
                hasEverStreamed: true,
                liveMarkdownRenderingEnabled: false
            )
            .id("remount-\(ackID.toHexDashString())")
        }
        .frame(width: 345, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .environment(\.scenePhase, .active))
        window.rootViewController = remountHost
        try await waitUntil(host: remountHost) {
            remountHost.sizeThatFits(in: CGSize(width: 345, height: 800)).height > 24
        }
        XCTAssertFalse(ChatLiveEntranceRegistry.hasRevealed(ackSegmentedKey), "已展示过的气泡在切呈现模式重建时不得重播淡入")
    }

    func testAmberMarkdownAstCacheSharesParseWithMediaParserAndSupportsBackgroundPrewarm() async {
        AmberMarkdownAstCache.shared.resetForTesting()
        defer { AmberMarkdownAstCache.shared.resetForTesting() }

        let imageMarkdown = "前导说明。\n\n![封面图](https://example.com/cover.png)\n\n正文收尾。"
        let mediaPlan = ChatMarkdownMediaParser.parse(imageMarkdown, completedUTF8Count: imageMarkdown.utf8.count)
        XCTAssertEqual(mediaPlan.segments.count, 2)
        XCTAssertEqual(AmberMarkdownAstCache.shared.ffiParseCountForTesting, 1, "首次媒体解析应走共享 AST 缓存")

        // Static AmberMarkdownView rendering the same markdown hits the exact cached AST with 0 extra FFI parses.
        let cached = AmberMarkdownAstCache.shared.result(for: imageMarkdown)
        XCTAssertFalse(cached.failed)
        XCTAssertFalse(cached.children.isEmpty)
        XCTAssertEqual(AmberMarkdownAstCache.shared.ffiParseCountForTesting, 1, "静态 Markdown 视图复用缓存不得二次触发 Rust FFI")

        // Ordinary link without `![` or video extension must short-circuit before FFI.
        let ordinaryLink = "查看[官方文档](https://example.com/docs/guide)与数组 `items[0]`。"
        XCTAssertFalse(ChatMarkdownMediaParser.mayContainMediaSyntax(ordinaryLink))
        XCTAssertTrue(ChatMarkdownMediaParser.parse(ordinaryLink, completedUTF8Count: ordinaryLink.utf8.count).segments.isEmpty)
        XCTAssertEqual(AmberMarkdownAstCache.shared.ffiParseCountForTesting, 1, "普通链接与方括号文本不应触发媒体 AST 解析")

        // Background prewarm populates cache off main thread so subsequent main-thread lookup is a 0-FFI hit.
        let prewarmDoc = "## 背景预热标题\n\n这里是一段带**粗体**的历史消息。"
        await AmberMarkdownAstCache.shared.prewarm(prewarmDoc).value
        XCTAssertNotNil(AmberMarkdownAstCache.shared.cachedResult(for: prewarmDoc))
        let countAfterPrewarm = AmberMarkdownAstCache.shared.ffiParseCountForTesting
        _ = AmberMarkdownAstCache.shared.result(for: prewarmDoc)
        XCTAssertEqual(AmberMarkdownAstCache.shared.ffiParseCountForTesting, countAfterPrewarm)

        // Rejected-strong fast byte gate skips Regex on plain prose while preserving CJK strong repair.
        let plain = AmberMarkdownView.repairRejectedStrong(in: "纯文本段落没有星号或双下划线。")
        XCTAssertEqual(String(plain.characters), "纯文本段落没有星号或双下划线。")
        let repairedStar = AmberMarkdownView.repairRejectedStrong(in: "这是**（重点内容）**说明")
        XCTAssertEqual(String(repairedStar.characters), "这是（重点内容）说明")
        XCTAssertTrue(repairedStar.runs.contains { $0.inlinePresentationIntent == .stronglyEmphasized })
        let repairedUnderscore = AmberMarkdownView.repairRejectedStrong(in: "中文__核心结论__末尾")
        XCTAssertEqual(String(repairedUnderscore.characters), "中文核心结论末尾")
        XCTAssertTrue(repairedUnderscore.runs.contains { $0.inlinePresentationIntent == .stronglyEmphasized })
    }

    func testSegmentedCommitScannerMatchesLegacyFullScanInLinearDeltaBytes() {
        ChatSegmentedMarkdownCommitPolicy.resetScannerPoolForTesting()

        // Mixed Markdown with paragraphs, code fences (containing blank lines),
        // display math blocks (containing blank lines), single-line math, <amber-split/>,
        // CRLF newlines, and emoji surrogate pairs.
        var fullText = ""
        for idx in 1...25 {
            fullText += "## 第 \(idx) 节 👨‍👩‍👧‍👦\n\n"
            fullText += "这是第 \(idx) 节的正文说明，涵盖流式解析与增量状态机边界校验。\n\n"
            if idx % 5 == 0 {
                fullText += "```swift\nfunc step\(idx)() {\n\n    print(\(idx))\n}\n```\n\n"
            }
            if idx % 7 == 0 {
                fullText += "$$\na_\(idx) + b_\(idx)\n\n= c_\(idx)\n$$\n\n"
            }
            if idx % 8 == 0 {
                fullText += "$$E = mc^2$$\n\n"
                fullText += "<AMBER-SPLIT />\r\n\r\n"
            }
        }
        fullText += "末尾未闭合的最后一行仍在流式吐字中"

        // Verify standalone split line fast gate + case-insensitivity.
        XCTAssertFalse(isStandaloneAssistantBubbleSplitLine("普通正文不以尖括号开头"))
        XCTAssertFalse(isStandaloneAssistantBubbleSplitLine("<div>not split</div>"))
        XCTAssertTrue(isStandaloneAssistantBubbleSplitLine("<amber-split/>"))
        XCTAssertTrue(isStandaloneAssistantBubbleSplitLine("<AMBER-SPLIT />"))
        XCTAssertTrue(isStandaloneAssistantBubbleSplitLine("<amber-split>"))

        // Stream incrementally in ~40-byte chunks and compare every single delta with legacy full scan.
        var scanner = ChatSegmentedMarkdownCommitScanner()
        var index = fullText.startIndex
        var deltaCount = 0
        var prevCommitted = 0
        while index < fullText.endIndex {
            let next = fullText.index(index, offsetBy: 18, limitedBy: fullText.endIndex) ?? fullText.endIndex
            let prefix = String(fullText[..<next])
            let incremental = scanner.committedUTF16Count(
                in: prefix,
                isStreaming: true,
                previouslyCommittedUTF16Count: prevCommitted
            )
            let legacy = ChatSegmentedMarkdownCommitPolicy.legacyFullScanCommittedUTF16CountForTesting(
                in: prefix,
                isStreaming: true,
                previouslyCommittedUTF16Count: prevCommitted
            )
            XCTAssertEqual(incremental, legacy, "增量扫描在第 \(deltaCount) 个 delta 与全量基线不一致")
            let pooled = ChatSegmentedMarkdownCommitPolicy.committedUTF16Count(
                in: prefix,
                isStreaming: true,
                previouslyCommittedUTF16Count: prevCommitted
            )
            XCTAssertEqual(pooled, legacy, "静态池化入口在第 \(deltaCount) 个 delta 与全量基线不一致")
            prevCommitted = incremental
            index = next
            deltaCount += 1
        }
        XCTAssertGreaterThan(deltaCount, 80)
        XCTAssertLessThanOrEqual(
            scanner.totalScannedUTF8Count,
            fullText.utf8.count + 16,
            "O(Δ) 增量扫描累计字节数应与全文长度线性等价（实际 \(scanner.totalScannedUTF8Count) vs 全文 \(fullText.utf8.count)）"
        )

        // Non-append replacement resets cleanly and matches legacy.
        let replaced = "全新替换的第一段。\n\n第二段半截"
        let replacedResult = scanner.committedUTF16Count(in: replaced, isStreaming: true)
        XCTAssertTrue(scanner.didReset)
        XCTAssertEqual(
            replacedResult,
            ChatSegmentedMarkdownCommitPolicy.legacyFullScanCommittedUTF16CountForTesting(in: replaced, isStreaming: true)
        )
    }

    func testStableStreamingMarkdownPrefixSplitterRespectsCommonMarkAndFreezesIncrementally() async {
        // 1. Never split inside open code fence, display math, loose list, indented continuation, or ref links.
        let openCode = "```swift\n" + String(repeating: "let x = 1\n\n", count: 80) + "let tail = 2"
        XCTAssertTrue(
            ChatStableStreamingMarkdownPrefixSplitter.nextFreezeSplits(
                in: openCode,
                tailStartUTF8Offset: 0,
                minimumChunkBytes: 256,
                minimumSplitEndUTF8Offset: 0
            ).isEmpty,
            "围栏代码块内部空行绝不能切分"
        )

        let looseList = (1...40).map { "- 列表项 \($0)：" + String(repeating: "详细描述", count: 8) }.joined(separator: "\n\n")
        XCTAssertTrue(
            ChatStableStreamingMarkdownPrefixSplitter.nextFreezeSplits(
                in: looseList,
                tailStartUTF8Offset: 0,
                minimumChunkBytes: 256,
                minimumSplitEndUTF8Offset: 0
            ).isEmpty,
            "宽松列表各项之间绝不能拆散"
        )

        let refDoc = String(repeating: "参考[链接][r1]的说明段落。\n\n", count: 30) + "[r1]: https://example.com\n"
        XCTAssertTrue(
            ChatStableStreamingMarkdownPrefixSplitter.nextFreezeSplits(
                in: refDoc,
                tailStartUTF8Offset: 0,
                minimumChunkBytes: 256,
                minimumSplitEndUTF8Offset: 0
            ).isEmpty,
            "含引用链接定义的文档不应跨块拆分"
        )

        // 2. Drive a 40-paragraph (~8KB) stream incrementally and assert prefix freezing keeps tail bounded.
        var steps: [String] = []
        var cumulative = ""
        for idx in 1...40 {
            if !cumulative.isEmpty { cumulative += "\n\n" }
            cumulative += "## 第 \(idx) 段\n\n这里是一段连续生成的中文 Markdown 正文，用于验证前缀块冻结后仅解析尾部活跃段落。"
            steps.append(cumulative)
        }
        let naiveFullBytes = steps.reduce(0) { $0 + $1.utf8.count }

        for coalesced in [true, false] {
            let metrics = await ChatStableStreamingMarkdownControllerTestSupport.measureIncrementalStreamParsing(
                steps: steps,
                coalesced: coalesced
            )
            XCTAssertTrue(metrics.finalTextMatched)
            XCTAssertGreaterThanOrEqual(metrics.frozenChunkCount, 4, "8KB 流式文档应冻结多个前缀块")
            XCTAssertLessThan(metrics.lastTailUTF8Bytes, 2_500, "活跃尾块应稳定控制在 1-2 段落内")
            XCTAssertLessThan(
                metrics.totalParsedUTF8Bytes * 3,
                naiveFullBytes,
                "前缀冻结应显著降低累计解析字节数（coalesced=\(coalesced), parsed=\(metrics.totalParsedUTF8Bytes), naive=\(naiveFullBytes)）"
            )
        }
    }

    func testLateReferenceDefinitionInvalidatesAWholeFrozenDocument() async {
        let prefix = "[先前的引用][source] " + String(repeating: "长段落", count: 140)
        let initial = prefix + "\n\n追记"
        let final = initial + "\n\n[source]: https://example.com\n"

        for coalesced in [true, false] {
            let frozen = await ChatStableStreamingMarkdownControllerTestSupport.measureIncrementalStreamParsing(
                steps: [initial], coalesced: coalesced
            )
            XCTAssertGreaterThan(frozen.frozenChunkCount, 0)
            let resolved = await ChatStableStreamingMarkdownControllerTestSupport.measureIncrementalStreamParsing(
                steps: [initial, final], coalesced: coalesced
            )
            XCTAssertTrue(resolved.finalTextMatched)
            XCTAssertEqual(resolved.frozenChunkCount, 0)
            XCTAssertEqual(resolved.lastTailUTF8Bytes, final.utf8.count)
        }
    }

    func testSegmentedScannerDiscardsCachedCommitWhenAnInteriorBoundaryChanges() {
        let head = String(repeating: "a", count: 160)
        let tail = String(repeating: "b", count: 300)
        var scanner = ChatSegmentedMarkdownCommitScanner()
        XCTAssertEqual(scanner.committedUTF16Count(in: head + "\n<amber-split/>\n" + tail, isStreaming: true), head.utf16.count)

        let replacement = head + "\n<amber-other/>\n" + tail + "c"
        XCTAssertEqual(scanner.committedUTF16Count(in: replacement, isStreaming: true), 0)
        XCTAssertTrue(scanner.didReset)
    }

    func testThinGateModifiersPreserveStructuralIdentityAcrossActiveToIdleTransitions() async throws {
        ChatLiveEntranceRegistry.resetForTesting()
        ChatUserSendEntranceGate.resetForTesting()
        defer {
            ChatLiveEntranceRegistry.resetForTesting()
            ChatUserSendEntranceGate.resetForTesting()
        }

        final class IdentityCounter {
            var initCount = 0
            var appearCount = 0
            var disappearCount = 0
        }

        final class ProbeToken: ObservableObject {
            let counter: IdentityCounter
            init(counter: IdentityCounter) {
                self.counter = counter
                counter.initCount += 1
            }
        }

        struct IdentityProbeChild: View {
            @StateObject private var token: ProbeToken
            let counter: IdentityCounter
            init(counter: IdentityCounter) {
                self.counter = counter
                _token = StateObject(wrappedValue: ProbeToken(counter: counter))
            }
            var body: some View {
                Text("probe-\(token.counter.initCount)")
                    .onAppear { counter.appearCount += 1 }
                    .onDisappear { counter.disappearCount += 1 }
            }
        }

        final class HarnessModel: ObservableObject {
            @Published var preRevealedLive = true
            @Published var delayedLive = false
            @Published var tailActive = false
            @Published var userSendRevision = 0
        }

        struct HarnessView: View {
            @ObservedObject var model: HarnessModel
            let preRevealedCounter: IdentityCounter
            let delayedCounter: IdentityCounter
            let tailCounter: IdentityCounter
            let userCounter: IdentityCounter
            let preRevealedKey: String
            let delayedKey: String
            let userKey: String

            var body: some View {
                VStack {
                    IdentityProbeChild(counter: preRevealedCounter)
                        .chatLiveEntrance(key: preRevealedKey, isLive: model.preRevealedLive)
                    IdentityProbeChild(counter: delayedCounter)
                        .chatLiveEntrance(key: delayedKey, isLive: model.delayedLive)
                    IdentityProbeChild(counter: tailCounter)
                        .modifier(ChatSwiftUIStreamingTailVisibilityModifier(
                            active: model.tailActive,
                            assumeVisible: true,
                            onVisibilityChanged: { _ in }
                        ))
                    IdentityProbeChild(counter: userCounter)
                        .chatUserSendEntrance(key: userKey)
                        .accessibilityValue("\(model.userSendRevision)")
                }
                .environment(\.scenePhase, .active)
            }
        }

        let preRevealedKey = "identity-pre-revealed"
        let delayedKey = "identity-delayed"
        let userKey = "identity-user"
        _ = ChatLiveEntranceRegistry.claim(preRevealedKey)
        ChatUserSendEntranceGate.arm(userKey)

        let preRevealedCounter = IdentityCounter()
        let delayedCounter = IdentityCounter()
        let tailCounter = IdentityCounter()
        let userCounter = IdentityCounter()
        let model = HarnessModel()

        let host = UIHostingController(rootView: HarnessView(
            model: model,
            preRevealedCounter: preRevealedCounter,
            delayedCounter: delayedCounter,
            tailCounter: tailCounter,
            userCounter: userCounter,
            preRevealedKey: preRevealedKey,
            delayedKey: delayedKey,
            userKey: userKey
        ))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }

        try await pump(host: host, milliseconds: 64)
        XCTAssertEqual(preRevealedCounter.initCount, 1)
        XCTAssertEqual(userCounter.initCount, 1)

        // 1. Pre-revealed live bubble finishing (`true -> false`) must never flip `if -> else` or remount.
        model.preRevealedLive = false
        try await pump(host: host, milliseconds: 64)
        XCTAssertEqual(preRevealedCounter.initCount, 1, "已显露的活跃气泡在 isLive: true->false 时不得销毁重建子树")
        XCTAssertEqual(preRevealedCounter.disappearCount, 0)

        // 2. Rows starting inactive (`false -> true -> false`) must latch on outer Group and never remount on `true -> false`.
        model.delayedLive = true
        model.tailActive = true
        try await pump(host: host, milliseconds: 64)
        let delayedInitsAfterActivate = delayedCounter.initCount
        let delayedDisappearsAfterActivate = delayedCounter.disappearCount
        let tailInitsAfterActivate = tailCounter.initCount
        let tailDisappearsAfterActivate = tailCounter.disappearCount

        model.delayedLive = false
        model.tailActive = false
        try await pump(host: host, milliseconds: 64)
        XCTAssertEqual(delayedCounter.initCount, delayedInitsAfterActivate, "ChatLiveEntranceModifier 进入活跃态后再翻 false 不得切回 else 重建")
        XCTAssertEqual(delayedCounter.disappearCount, delayedDisappearsAfterActivate)
        XCTAssertEqual(tailCounter.initCount, tailInitsAfterActivate, "ChatSwiftUIStreamingTailVisibilityModifier 进入活跃态后再翻 false 不得切回 else 重建")
        XCTAssertEqual(tailCounter.disappearCount, tailDisappearsAfterActivate)

        // 3. Armed user-send bubble stays latched after freshness window expires (`armedNow: true -> false`).
        ChatUserSendEntranceGate.resetForTesting()
        model.userSendRevision &+= 1
        try await pump(host: host, milliseconds: 64)
        XCTAssertEqual(userCounter.initCount, 1, "ChatUserSendEntranceModifier 在 armedNow 过期后不得切回 else 重建")
        XCTAssertEqual(userCounter.disappearCount, 0)
    }

    private func paragraphText(in view: UIView) -> String {
        if let textView = view as? UITextView {
            return textView.text ?? ""
        }
        return view.subviews.map { paragraphText(in: $0) }.joined()
    }

    private func tableScrollView(in view: UIView) -> UIScrollView? {
        if let scrollView = view as? UIScrollView, !(scrollView is UITextView) {
            return scrollView
        }
        return view.subviews.lazy.compactMap { self.tableScrollView(in: $0) }.first
    }

    private func pump(host: UIViewController, milliseconds: Int) async throws {
        for _ in 0..<max(1, milliseconds / 16) {
            try await Task.sleep(for: .milliseconds(16))
            host.view.layoutIfNeeded()
        }
    }

    private func waitUntil(
        host: UIViewController,
        file: StaticString = #filePath,
        line: UInt = #line,
        condition: () -> Bool
    ) async throws {
        for _ in 0..<250 {
            host.view.layoutIfNeeded()
            if condition() { return }
            try await Task.sleep(for: .milliseconds(16))
        }
        XCTFail("流式渲染未在 4 秒内到达预期状态", file: file, line: line)
    }
}

private actor SegmentedGateBox {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    func open() {
        guard !isOpen else { return }
        isOpen = true
        let pending = waiters
        waiters.removeAll()
        for waiter in pending {
            waiter.resume()
        }
    }
}
