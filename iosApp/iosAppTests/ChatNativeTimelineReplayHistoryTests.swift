import XCTest
import SwiftUI
import QuartzCore
import Shared
@testable import SwiftStreamingMarkdown
@testable import iosApp

@MainActor
final class ChatNativeTimelineReplayHistoryTests: ChatNativeTimelineReplayTestCase {

    func testContainerRelativeHeightTracksKeyboardViewport() throws {
        let user = makeUserMessage("第一轮")
        ChatUserSendEntranceGate.arm("local-user:\(user.id.toHexDashString())")
        let fixture = makeFixture(exclusiveWindow: true) {
            $0.messages = [user]
            $0.send(.userAppend)
        }
        defer { fixture.tearDown() }
        let field = UITextField(frame: CGRect(x: 8, y: 100, width: 100, height: 40))
        fixture.window.addSubview(field)
        defer { field.removeFromSuperview() }
        XCTAssertTrue(pumpUntil(timeout: 3) { (fixture.scrollView?.contentSize.height ?? 0) > 300 })
        let scroll = try XCTUnwrap(fixture.scrollView)
        func verify(_ state: String) -> CGFloat {
            let insets = scroll.adjustedContentInset
            let visible = scroll.bounds.height - insets.top - insets.bottom
            // First user starts at y=0. With all outer padding restored, the laid-out
            // floor and its padding measure exactly the containerRelativeFrame length.
            let relative = scroll.contentSize.height
            print("[stage-viewport] \(state) relative=\(relative) bounds=\(scroll.bounds.height) insets=\(insets) visible=\(visible)")
            XCTAssertEqual(relative, visible, accuracy: 1, state)
            return visible
        }
        let hidden = verify("hidden")
        XCTAssertTrue(field.becomeFirstResponder())
        pump(seconds: 1)
        let shown = verify("shown")
        XCTAssertLessThan(shown, hidden - 100, "The software keyboard must occupy the viewport")
        XCTAssertTrue(field.resignFirstResponder())
        pump(seconds: 0.8)
        XCTAssertEqual(verify("dismissed"), hidden, accuracy: 1)
    }

    func testComposerKeepsBlockedDraftAndStagesAcceptedMessageBelowTopBar() async throws {
        var anchorFrame = CGRect.null
        NativeChatTimelineView.onTurnStageAnchorFrameForTesting = { anchorFrame = $0 }
        defer { NativeChatTimelineView.onTurnStageAnchorFrameForTesting = nil }
        let suite = "ComposerStage-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: directory) }
        let conversations = IOSConversationStore(baseDirectory: directory, subagentConversationIDsProvider: { [] })
        await conversations.bootstrap()
        let settings = SettingsStore(userDefaults: defaults)
        let shared = IOSSharedSettingsStore(userDefaults: defaults)
        let model = ChatViewModel(settingsStore: settings, sharedSettings: shared, autoGenerateResponses: false)
        model.conversationStore = conversations
        model.reloadFromStore()
        let conversationID = try XCTUnwrap(model.currentConversationId?.toHexDashString())
        let gateway = MacGatewayStore.shared
        let oldCloudTurns = (0..<8).map { index in
            MacGatewayCloudDialoguePersistedSubmission(gatewayId: "fixture", deviceId: "fixture", kind: .mainMessage,
                requestId: UUID().uuidString, workItemId: nil, text: "上午云端轮次 \(index)", receipt: nil,
                lastError: nil, updatedAt: Date(timeIntervalSince1970: Double(index + 1)), conversationId: conversationID)
        }
        gateway.cloudDialogueSubmissions.append(contentsOf: oldCloudTurns)
        defer { gateway.cloudDialogueSubmissions.removeAll { $0.conversationId == conversationID } }
        XCTAssertEqual(gateway.allUnifiedDelegatedRuns(for: conversationID).count, oldCloudTurns.count)
        let root = ChatView(settingsStore: settings, sharedSettings: shared, viewModel: model)
            .environment(conversations)
            .environment(ConversationActivityCenter(conversationStore: conversations))
            .environment(RouterPath())
        let host = UIHostingController(rootView: root)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
        window.rootViewController = host
        window.makeKeyAndVisible()
        try await Task.sleep(for: .milliseconds(500))
        model.messages = longConversation(turns: 10)
        model.bumpMessageRevision(reason: .initialLoad)
        try await Task.sleep(for: .milliseconds(500))

        func composer(in view: UIView) -> UITextView? {
            if let input = view as? UITextView, input.delegate is ComposerInputTextView.Coordinator { return input }
            for child in view.subviews {
                if let input = composer(in: child) { return input }
            }
            return nil
        }
        let input = try XCTUnwrap(composer(in: host.view))
        let delegate = try XCTUnwrap(input.delegate as? ComposerInputTextView.Coordinator)
        XCTAssertTrue(input.becomeFirstResponder())
        input.insertText("   ")
        try await Task.sleep(for: .milliseconds(500))
        let priorCount = model.messages.count
        delegate.parent.onSubmit()
        XCTAssertTrue(input.isFirstResponder)
        XCTAssertEqual(input.text, "   ")
        XCTAssertEqual(model.messages.count, priorCount)

        input.insertText("请给这一轮回复留出空间")
        delegate.parent.onSubmit()
        XCTAssertFalse(input.isFirstResponder)
        XCTAssertEqual(model.messages.count, priorCount + 1)
        try await Task.sleep(for: .milliseconds(800))
        XCTAssertEqual(input.text, "")
        let scroll = try XCTUnwrap(Fixture.findScrollView(in: host.view))
        XCTAssertFalse(anchorFrame.isNull)
        let top = anchorFrame.minY - scroll.convert(scroll.bounds, to: host.view).minY - scroll.adjustedContentInset.top
        let clearance = ChatTopBarLayout.controlsHeight + ChatTopBarLayout.softEdgeExtension - ChatTopBarLayout.toolbarHeight
        print("[send-stage] composer bubbleTop=\(top) topClearance=\(clearance)")
        XCTAssertEqual(top, clearance + 12, accuracy: 2)
        let attachment = XCTAttachment(image: UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        })
        attachment.name = "composer-after-send"
        attachment.lifetime = .keepAlways
        add(attachment)

        let replyText = "本机实时回复已经出现在新消息下方。"
        model.generationActiveOverrideForTesting = { _ in true }
        model.messages.append(makeAssistantMessage(text: replyText, finished: false))
        model.bumpMessageRevision(reason: .streamDelta)
        try await Task.sleep(for: .milliseconds(600))
        let reply = try XCTUnwrap(ScrollFrameProbe.paragraph(in: host.view, withPrefix: replyText))
        let replyFrame = reply.convert(reply.bounds, to: window)
        XCTAssertGreaterThanOrEqual(replyFrame.minY, anchorFrame.maxY - 1)
        XCTAssertLessThan(replyFrame.maxY, input.convert(input.bounds, to: window).minY)

    }

    func testArmedSendPushesUserBubbleUpAndHandsOffToStreaming() async throws {
        var anchorFrame = CGRect.null
        NativeChatTimelineView.onTurnStageAnchorFrameForTesting = { anchorFrame = $0 }
        defer { NativeChatTimelineView.onTurnStageAnchorFrameForTesting = nil }
        let fixture = makeFixture(exclusiveWindow: true) { $0.messages = longConversation(turns: 12) }
        defer { fixture.tearDown() }
        try await Task.sleep(for: .milliseconds(550))
        XCTAssertTrue(fixture.model.latestViewport.isAtBottom)
        let scroll = try XCTUnwrap(fixture.scrollView)
        let field = UITextField(frame: CGRect(x: 8, y: 100, width: 100, height: 40))
        fixture.window.addSubview(field)
        defer { field.removeFromSuperview() }
        XCTAssertTrue(field.becomeFirstResponder())
        try await Task.sleep(for: .milliseconds(700))
        let user = makeUserMessage("给这轮回复留出空间")
        ChatUserSendEntranceGate.arm("local-user:\(user.id.toHexDashString())")
        fixture.model.messages.append(user)
        fixture.model.send(.userAppend)
        XCTAssertTrue(field.resignFirstResponder())
        try await Task.sleep(for: .milliseconds(800))

        XCTAssertFalse(anchorFrame.isNull)
        func bubbleTop() -> CGFloat {
            anchorFrame.minY - scroll.convert(scroll.bounds, to: fixture.host.view).minY - scroll.adjustedContentInset.top
        }
        let top = bubbleTop()
        let height = scroll.contentSize.height
        XCTAssertEqual(top, 12, accuracy: 2)
        var text = "连续正文开始。"
        let reply = makeAssistantMessage(text: text, finished: false)
        fixture.model.isGenerationActive = true
        fixture.model.messages.append(reply)
        fixture.model.send(.streamDelta)
        try await Task.sleep(for: .milliseconds(400))
        let shortReplyTop = bubbleTop()
        XCTAssertEqual(shortReplyTop, top, accuracy: 1)
        XCTAssertEqual(scroll.contentSize.height, height, accuracy: 1)
        XCTAssertTrue(fixture.model.latestViewport.isAtBottom)

        var overflowSamples = 0
        var maximumBottomGap: CGFloat = 0
        for index in 1...36 {
            text += "\n\n第\(index)段。本轮回复继续向下增长，写到屏幕之外。"
            fixture.model.messages[fixture.model.messages.count - 1] = makeAssistantMessage(id: reply.id, text: text, finished: false)
            fixture.model.send(.streamDelta)
            try await Task.sleep(for: .milliseconds(50))
            if scroll.contentSize.height > height + 1 {
                overflowSamples += 1
                let bottomGap = scroll.contentSize.height - (scroll.bounds.maxY - scroll.adjustedContentInset.bottom)
                maximumBottomGap = max(maximumBottomGap, abs(bottomGap))
            }
        }
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertGreaterThan(overflowSamples, 1)
        XCTAssertLessThanOrEqual(maximumBottomGap, 2)
        print("[send-stage] bubbleTop=\(top) shortReplyTop=\(shortReplyTop) overflowSamples=\(overflowSamples) maxGap=\(maximumBottomGap)")
        XCTAssertGreaterThan(scroll.contentSize.height, height + 100)
        XCTAssertTrue(fixture.model.latestViewport.isAtBottom)
        let visibleBottom = scroll.bounds.maxY - scroll.adjustedContentInset.bottom
        XCTAssertEqual(visibleBottom, scroll.contentSize.height, accuracy: 2)
    }

    func testConversationSwitchClearsShortReplySpaceAndUnarmedAppendKeepsNaturalHeight() throws {
        let history = longConversation(turns: 8)
        let fixture = makeFixture { $0.messages = history }
        defer { fixture.tearDown() }
        XCTAssertTrue(pumpUntil(timeout: 4) { fixture.model.latestViewport.isAtBottom })
        let scroll = try XCTUnwrap(fixture.scrollView)
        let user = makeUserMessage("同一条自然高度对照消息")
        fixture.model.messages.append(user)
        fixture.model.send(.userAppend)
        pump(seconds: 0.5)
        let naturalHeight = scroll.contentSize.height
        fixture.model.messages = history
        fixture.model.send(.conversationSwitch)
        pump(seconds: 0.4)
        ChatUserSendEntranceGate.arm("local-user:\(user.id.toHexDashString())")
        fixture.model.messages.append(user)
        fixture.model.send(.userAppend)
        pump(seconds: 0.5)
        let stagedHeight = scroll.contentSize.height
        XCTAssertGreaterThan(stagedHeight, naturalHeight + 300)
        fixture.model.send(.generationCompleted)
        pump(seconds: 0.4)
        XCTAssertEqual(scroll.contentSize.height, stagedHeight, accuracy: 1)
        fixture.model.send(.conversationSwitch)
        pump(seconds: 0.4)
        XCTAssertEqual(scroll.contentSize.height, naturalHeight, accuracy: 1)
        XCTAssertTrue(fixture.model.latestViewport.isAtBottom)
    }

    func testConversationEntryAnchorsToBottom() {
        var delayBackfill = true
        NativeChatTimelineView.shouldDeferProgressiveHistoryBackfillForTesting = { delayBackfill }
        defer { NativeChatTimelineView.shouldDeferProgressiveHistoryBackfillForTesting = nil }
        let fixture = makeFixture()
        defer { fixture.tearDown() }

        fixture.model.messages = longConversation(turns: 225)
        fixture.model.send(.initialLoad)

        // Native timeline 首帧解析后泵到入场锚定完成。
        pumpUntil(timeout: 4.0) {
            fixture.model.latestViewport.isAtBottom && fixture.model.latestViewport.isContentScrollable
        }
        let viewport = fixture.model.latestViewport

        if let scrollView = fixture.scrollView {
            print(
                "[REPLAY-DIAG] entry offsetY=\(scrollView.contentOffset.y) " +
                "contentH=\(scrollView.contentSize.height) boundsH=\(scrollView.bounds.height) " +
                "insets=\(scrollView.adjustedContentInset) viewport=\(viewport) " +
                "history=\(fixture.model.viewportHistory.count)"
            )
        }
        XCTAssertTrue(viewport.isContentScrollable, "225 轮对话必须可滚动")
        XCTAssertEqual(fixture.model.requestedVariantIndices, Set(438..<450),
                       "从空页进入时首帧只构建最后 12 条，并保留绝对索引")
        XCTAssertTrue(viewport.isAtBottom, "进入长会话必须锚定到底部(入场重试梯)")
        XCTAssertFalse(viewport.followPaused)
        XCTAssertFalse(viewport.showScrollToBottom)
        delayBackfill = false
        XCTAssertTrue(pumpUntil(timeout: 4) {
            fixture.model.requestedVariantIndices == Set(390..<450) && fixture.model.latestViewport.isAtBottom
        }, "补齐 60 条后仍须保持贴底")
    }

    func testConversationAndBranchSwitchDoNotRenderPreviousHistoryWindow() {
        for reason in [ChatMessageUpdateReason.conversationSwitch, .branchChange] {
            var delayBackfill = true
            NativeChatTimelineView.shouldDeferProgressiveHistoryBackfillForTesting = { delayBackfill }
            defer { NativeChatTimelineView.shouldDeferProgressiveHistoryBackfillForTesting = nil }
            let fixture = makeFixture { $0.messages = longConversation(turns: 2) }
            defer { fixture.tearDown() }
            pump(seconds: 0.1)
            fixture.model.requestedVariantIndices.removeAll()
            fixture.model.messages = longConversation(turns: 225)
            fixture.model.send(reason)
            XCTAssertTrue(pumpUntil(timeout: 4) {
                fixture.model.requestedVariantIndices.contains(449)
            })
            XCTAssertEqual(fixture.model.requestedVariantIndices, Set(438..<450),
                           "切换或分支变更的第一帧不能沿用上一段短会话的窗口")
            delayBackfill = false
            XCTAssertTrue(pumpUntil(timeout: 4) {
                fixture.model.requestedVariantIndices == Set(390..<450)
            }, "切换后仍须补齐正确会话的 60 条历史")
        }
    }

    func testScrollingToHistoryTopAutomaticallyPrependsOnePageAndPreservesPosition() throws {
        let fixture = makeFixture { $0.messages = longConversation(turns: 90) }
        defer { fixture.tearDown() }
        XCTAssertTrue(pumpUntil(timeout: 4) {
            fixture.model.latestViewport.isAtBottom && fixture.model.latestViewport.isContentScrollable
        })
        pump(seconds: 0.5)
        XCTAssertEqual(fixture.model.requestedVariantIndices, Set(120..<180),
                       "入场不得自动展开全部历史")
        let scrollView = try XCTUnwrap(fixture.scrollView)
        for firstIndex in [60, 0] {
            let previousHeight = scrollView.contentSize.height
            let topOffset = -scrollView.adjustedContentInset.top
            scrollView.setContentOffset(CGPoint(x: 0, y: topOffset), animated: false)
            XCTAssertTrue(pumpUntil(timeout: 4) {
                fixture.model.requestedVariantIndices.contains(firstIndex) &&
                    scrollView.contentSize.height > previousHeight && scrollView.contentOffset.y > topOffset + 100
            }, "滚到顶部应自动加载下一页，无需点按钮")
            pump(seconds: 0.25)
            XCTAssertEqual(fixture.model.requestedVariantIndices, Set(firstIndex..<180),
                           "一次触顶只加载一页，不连锁展开")
            XCTAssertEqual(scrollView.contentSize.height - scrollView.contentOffset.y,
                           previousHeight - topOffset, accuracy: 2,
                           "前插消息后原内容应停留在同一屏幕位置")
            XCTAssertFalse(fixture.model.latestViewport.isAtBottom)
        }
    }

    func testCompletedImageAnchorTargetsToolPartInsideTallMessageBeforeConsumption() throws {
        let defaults = UserDefaults.standard
        let viewedKey = ChatImageGenerationResumeConsumption.viewedCompletionIDKey
        let previousViewedID = defaults.object(forKey: viewedKey)
        defaults.removeObject(forKey: viewedKey)
        defer {
            if let previousViewedID {
                defaults.set(previousViewedID, forKey: viewedKey)
            } else {
                defaults.removeObject(forKey: viewedKey)
            }
        }

        let conversationID = "image-anchor-conversation"
        let toolCallID = "image-anchor-tool"
        let targetMessage = makeCompletedImageMessage(
            id: KotlinUuid.companion.random(),
            toolCallID: toolCallID
        )
        let targetMessageID = ChatMessageProjector.messageId(for: targetMessage)
        // Keep the image outside the initial message window so consumption also
        // proves that revealing history completes before the exact anchor scroll.
        let messages = longConversation(turns: 3) + [targetMessage] + longConversation(turns: 35)

        let imageFixture = makeFixture { model in
            model.followGeneration = false
            model.currentConversationID = conversationID
            model.messageAnchor = ChatMessageAnchor(
                conversationID: conversationID,
                messageID: targetMessageID,
                toolCallID: toolCallID
            )
        }
        defer { imageFixture.tearDown() }
        pump(seconds: 0.2)
        XCTAssertNil(defaults.string(forKey: viewedKey))
        imageFixture.model.messages = messages
        imageFixture.model.send(.conversationSwitch)
        XCTAssertTrue(pumpUntil(timeout: 6.0) {
            imageFixture.model.latestViewport.isContentScrollable &&
                imageFixture.model.latestViewport.followPaused &&
                !imageFixture.model.latestViewport.isAtBottom
        })
        pump(seconds: 0.4)

        let imageScrollView = try XCTUnwrap(imageFixture.scrollView)
        let imageOffsetY = imageScrollView.contentOffset.y
        let maximumOffsetY = imageScrollView.contentSize.height - imageScrollView.bounds.height +
            imageScrollView.adjustedContentInset.bottom
        XCTAssertGreaterThan(
            imageOffsetY,
            -imageScrollView.adjustedContentInset.top + 120,
            "精确图片锚点不能因目标未解析而停留在顶部"
        )
        XCTAssertLessThan(
            imageOffsetY,
            maximumOffsetY - 120,
            "精确图片锚点不能因目标未解析而停留在默认底部"
        )

        let expectedContextID = "\(conversationID)|\(targetMessageID)|\(toolCallID)"
        XCTAssertEqual(
            defaults.string(forKey: viewedKey),
            expectedContextID,
            "完成结果只能在真实 timeline 已提交精确图片滚动后消费"
        )
    }

    func testCompletedLongHistoryKeepsStableContentHeightDuringBidirectionalBrowse() {
        let fixture = makeFixture()
        defer { fixture.tearDown() }

        fixture.model.followGeneration = false
        fixture.model.messages = longHistoricalConversation()
        fixture.model.send(.initialLoad)
        pumpUntil(timeout: 6.0) {
            fixture.model.latestViewport.isAtBottom && fixture.model.latestViewport.isContentScrollable
        }
        pump(seconds: 0.8)

        guard let scrollView = fixture.scrollView else {
            return XCTFail("Expected the default Native timeline scroll view")
        }
        let probe = ScrollFrameProbe(scrollView: scrollView, rootView: fixture.host.view)
        probe.start()
        defer { probe.stop() }

        for fraction in [0.0, 0.72, 0.18, 1.0, 0.0, 1.0] {
            let maximumY = max(
                -scrollView.adjustedContentInset.top,
                scrollView.contentSize.height - scrollView.bounds.height +
                    scrollView.adjustedContentInset.bottom
            )
            let minimumY = -scrollView.adjustedContentInset.top
            scrollView.setContentOffset(
                CGPoint(x: 0, y: minimumY + (maximumY - minimumY) * fraction),
                animated: false
            )
            pump(seconds: 0.45)
        }

        let heights = probe.samples.map(\.contentHeight)
        var maximumCollapse: CGFloat = 0
        for index in 1..<heights.count {
            maximumCollapse = max(maximumCollapse, heights[index - 1] - heights[index])
        }
        let heightRange = (heights.max() ?? 0) - (heights.min() ?? 0)

        XCTAssertLessThan(
            maximumCollapse,
            ChatLayout.bottomStickThreshold,
            "完成态双向浏览不能因历史行重新测量产生结构性高度塌陷：" +
                "maxCollapse=\(maximumCollapse), range=\(heightRange)"
        )
        XCTAssertLessThan(
            heightRange,
            ChatLayout.bottomStickThreshold,
            "完成态双向浏览不能让同一条 eager timeline 的总高度来回漂移"
        )
    }

    func testShortContentDoesNotFakeScroll() {
        let fixture = makeFixture()
        defer { fixture.tearDown() }

        fixture.model.messages = [makeUserMessage("你好")]
        fixture.model.send(.initialLoad)
        pump(seconds: 0.5)

        let assistantId = KotlinUuid.companion.random()
        fixture.model.isGenerationActive = true
        var text = ""
        for index in 0..<5 {
            text += "好的\(index)。"
            let tail = makeAssistantMessage(id: assistantId, text: text, finished: false)
            if fixture.model.messages.last?.role == MessageRole.assistant {
                fixture.model.messages[fixture.model.messages.count - 1] = tail
            } else {
                fixture.model.messages.append(tail)
            }
            fixture.model.send(.streamDelta)
            pump(seconds: 0.05)
        }

        // 负向断言:固定泵一段时间,断言不良状态从未出现。
        pump(seconds: 1.2)
        let viewport = fixture.model.latestViewport
        XCTAssertFalse(viewport.isContentScrollable, "一屏内的短内容不得被判定为可滚动")
        XCTAssertFalse(viewport.showScrollToBottom)
        if let scrollView = fixture.scrollView {
            XCTAssertLessThan(
                abs(scrollView.contentOffset.y + scrollView.adjustedContentInset.top),
                8,
                "短内容不得产生假滚动位移"
            )
        }
    }

    func testCapsuleSpacingDoesNotChangeAcrossToolRounds() throws {
        let fixture = makeFixture()
        defer { fixture.tearDown() }
        let instant = KotlinInstant.companion.fromEpochMilliseconds(epochMilliseconds: 0)
        let parts: [UIMessagePart] = [
            UIMessagePart.Reasoning(reasoning: "核对资料", createdAt: instant, finishedAt: instant, metadata: nil),
            UIMessagePart.Tool(toolCallId: "first", toolName: "search_web", input: "{}",
                               output: [UIMessagePart.Text(text: "完成", metadata: nil)],
                               approvalState: ToolApprovalState.Auto.shared, streamIndex: nil, metadata: nil),
            UIMessagePart.Tool(toolCallId: "next", toolName: "scrape_web", input: "{}",
                               output: [UIMessagePart.Text(text: "完成", metadata: nil)],
                               approvalState: ToolApprovalState.Auto.shared, streamIndex: nil, metadata: nil)
        ]
        func assistant(_ parts: [UIMessagePart]) -> UIMessage {
            UIMessage(id: KotlinUuid.companion.random(), role: MessageRole.assistant, parts: parts,
                      annotations: [], createdAt: chatNowLocalDateTime(), finishedAt: chatNowLocalDateTime(),
                      modelId: nil, usage: nil, translation: nil)
        }
        let user = makeUserMessage("查询资料")
        fixture.model.messages = [user]
        fixture.model.send(.initialLoad)
        pump(seconds: 0.5)
        let scrollView = try XCTUnwrap(fixture.scrollView)
        let userOnlyHeight = scrollView.contentSize.height
        XCTAssertGreaterThan(userOnlyHeight, 0)

        // 自 031958f6 起，纯思考与非媒体工具归入 isGlobalStatusOnly 隐藏状态行，
        // 统一由单行动态进度承载；无论合并在单条消息还是拆分为多条内部消息，
        // 既不得残留隐藏状态空隙，也不得因分段增加额外间距。
        let singleAssistant = assistant(parts)
        fixture.model.messages = [user, singleAssistant]
        fixture.model.send(.branchChange)
        pump(seconds: 0.8)
        let singleMessageHeight = scrollView.contentSize.height
        XCTAssertEqual(singleMessageHeight, userOnlyHeight, accuracy: 1,
                       "已完成的纯思考/非媒体工具状态行不应在时间线留下额外空隙")

        let splitAssistants = parts.map { assistant([$0]) }
        fixture.model.messages = [user] + splitAssistants
        fixture.model.send(.branchChange)
        pump(seconds: 0.8)
        XCTAssertEqual(scrollView.contentSize.height, singleMessageHeight, accuracy: 1,
                       "同一回合的思考和工具状态不能因内部消息分段而增加间距")

        // 挂载单行动态进度行时，单条消息与多轮分段消息的最终高度仍须完全一致。
        func makeActivity(anchor: UIMessage) -> ChatTimelineActivity {
            ChatTimelineActivity(
                anchorMessageID: anchor.id.toHexDashString(),
                hasAssistant: true,
                presentation: .activity(kind: .tool, title: "正在搜索网页", systemImage: "magnifyingglass", tint: .amber),
                tool: parts.last as? UIMessagePart.Tool,
                taskSlot: nil,
                plannedStages: [],
                stagePlanStartedUptime: nil,
                liveReasoningSummary: nil,
                tracksTaskLiveness: false,
                showsThought: false
            )
        }
        fixture.model.activity = makeActivity(anchor: singleAssistant)
        fixture.model.messages = [user, singleAssistant]
        fixture.model.send(.branchChange)
        pump(seconds: 0.8)
        let singleWithProgressHeight = scrollView.contentSize.height
        XCTAssertGreaterThan(singleWithProgressHeight, userOnlyHeight + 20,
                             "活跃单行动态进度必须真实占位渲染")

        fixture.model.activity = makeActivity(anchor: splitAssistants[0])
        fixture.model.messages = [user] + splitAssistants
        fixture.model.send(.branchChange)
        pump(seconds: 0.8)
        XCTAssertEqual(scrollView.contentSize.height, singleWithProgressHeight, accuracy: 1,
                       "带单行动态进度时，同一回合的思考和工具不能因内部消息分段而增加间距")
    }

    func testHiddenTaskStatusesDoNotAddTimelineGaps() throws {
        let fixture = makeFixture()
        defer { fixture.tearDown() }
        let user = makeUserMessage("查询资料")
        fixture.model.messages = [user]
        fixture.model.send(.initialLoad)
        pump(seconds: 0.5)
        let scrollView = try XCTUnwrap(fixture.scrollView)
        let initialHeight = scrollView.contentSize.height
        let instant = KotlinInstant.companion.fromEpochMilliseconds(epochMilliseconds: 0)
        let reasoning = UIMessage(id: KotlinUuid.companion.random(), role: MessageRole.assistant,
            parts: [UIMessagePart.Reasoning(reasoning: "核对资料", createdAt: instant, finishedAt: nil, metadata: nil)],
            annotations: [], createdAt: chatNowLocalDateTime(), finishedAt: nil, modelId: nil, usage: nil, translation: nil)
        fixture.model.messages.append(reasoning)
        fixture.model.isGenerationActive = true
        fixture.model.send(.streamDelta)
        pump(seconds: 0.5)
        XCTAssertEqual(scrollView.contentSize.height, initialHeight, accuracy: 1,
                       "隐藏的任务状态不能占用消息列表高度")
    }

    func testAssistantContinuationHasNoRepeatedHeaderGap() throws {
        let fixture = makeFixture()
        defer { fixture.tearDown() }
        let first = makeAssistantMessage(text: "第一轮工具后的说明", finished: true)
        let next = makeAssistantMessage(text: "下一轮工具后的结论", finished: false)
        fixture.model.messages = [makeUserMessage("查询资料"), first]
        fixture.model.send(.initialLoad)
        pump(seconds: 0.5)
        let scrollView = try XCTUnwrap(fixture.scrollView)
        let firstHeight = scrollView.contentSize.height
        fixture.model.isGenerationActive = true
        fixture.model.messages.append(next)
        fixture.model.send(.streamDelta)
        pump(seconds: 0.8)

        let nextParagraph = try XCTUnwrap(ScrollFrameProbe.paragraph(
            in: fixture.host.view, withPrefix: "下一轮工具后的结论"
        ))
        let continuedHeight = scrollView.contentSize.height
        // c4a3163f 将 ChatAssistantText 升级为带 ChatLayout.assistantTextPadding(14pt) 内边距的圆角气泡卡片，
        // 并将 ChatLayout.assistantPartSpacing 从 8pt 调整为 9pt；续答仍不重复渲染 ChatAgentName 标题。
        let expectedContinuationDelta = nextParagraph.bounds.height +
            ChatLayout.assistantTextPadding * 2 +
            ChatLayout.assistantPartSpacing
        XCTAssertEqual(continuedHeight - firstHeight, expectedContinuationDelta, accuracy: 1,
                       "续答只增加正文卡片与列表间距，不应重复标题或预留标题空白")
        fixture.model.isGenerationActive = false
        fixture.model.messages[2] = makeAssistantMessage(id: next.id, text: "下一轮工具后的结论", finished: true)
        fixture.model.send(.generationCompleted)
        pump(seconds: 0.8)
        XCTAssertEqual(scrollView.contentSize.height, continuedHeight, accuracy: 1)
    }

    func testCompletedMarkdownRemountKeepsFormattedContentAndHeight() {
        let text = """
        连续正文开始。**已完成的内容**在重新打开时保持格式。

        | 项目 | 结果 |
        | --- | --- |
        | 缓存 | 保持原有列宽和换行 |
        | 终态 | 不重新淡入 |
        """
        let messages = [makeAssistantMessage(text: text, finished: true)]
        let first = makeFixture()
        first.model.messages = messages
        first.model.send(.initialLoad)
        pump(seconds: 0.8)
        XCTAssertFalse(ScrollFrameProbe.hasRawMarkdown(in: first.host.view))
        let originalHeight = first.scrollView?.contentSize.height ?? 0
        XCTAssertGreaterThan(originalHeight, 0)
        first.tearDown()

        let reopened = makeFixture()
        defer { reopened.tearDown() }
        guard let scrollView = reopened.scrollView else {
            return XCTFail("Expected the native scroll view")
        }
        let probe = ScrollFrameProbe(scrollView: scrollView, rootView: reopened.host.view)
        probe.start()
        reopened.model.messages = messages
        reopened.model.send(.initialLoad)
        pump(seconds: 0.8)
        probe.stop()

        XCTAssertFalse(probe.samples.isEmpty)
        XCTAssertFalse(probe.samples.contains { $0.rawMarkdownVisible == true })
        XCTAssertEqual(scrollView.contentSize.height, originalHeight, accuracy: 0.5)
    }

    func testConversationSwitchResetsAndReanchors() {
        let fixture = makeFixture()
        defer { fixture.tearDown() }

        fixture.model.messages = longConversation(turns: 15)
        fixture.model.send(.initialLoad)
        pumpUntil(timeout: 4.0) { fixture.model.latestViewport.isAtBottom }

        // 程序化把视口挪离底部(不模拟拖拽——拖拽语义属真机;这里只制造
        // 「切换前视口不在底部」的前置状态)。
        if let scrollView = fixture.scrollView {
            scrollView.setContentOffset(
                CGPoint(x: 0, y: max(0, scrollView.contentOffset.y - 600)),
                animated: false
            )
        }
        pump(seconds: 0.3)

        // 切换到另一个长会话:必须清态并重新锚定到底部。
        fixture.model.messages = longConversation(turns: 10)
        fixture.model.send(.conversationSwitch)

        pumpUntil(timeout: 4.0) {
            fixture.model.latestViewport.isAtBottom && !fixture.model.latestViewport.followPaused
        }
        let viewport = fixture.model.latestViewport
        XCTAssertTrue(viewport.isAtBottom, "切换会话必须重新锚定到底部")
        XCTAssertFalse(viewport.followPaused, "切换会话必须清掉上个会话的暂停态")
        XCTAssertFalse(viewport.showScrollToBottom)
    }

    func testSqliteCursorPrependPreservesAnchorMinYWithinHalfPointAndStopsAtTop() async throws {
        let suite = "SqlitePrepend-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }

        // Seed 200 messages (100 turns) into SQLite so cold open loads the 80-node hot window
        // (indices 120..<200, hasOlder == true) with 120 older nodes remaining in SQLite (2 pages of 60).
        let seedStore = IOSConversationStore(baseDirectory: directory, subagentConversationIDsProvider: { [] })
        await seedStore.bootstrap()
        let conversationID = try XCTUnwrap(seedStore.currentConversation?.id)
        let fullMessages = longConversation(turns: 100)
        let seededConv = Conversation.companion.ofId(
            id: conversationID,
            assistantId: AssistantKt.DEFAULT_ASSISTANT_ID,
            messages: fullMessages.map { MessageNode.companion.of(message: $0) },
            newConversation: false
        )
        _ = try await seedStore.storage.saveConversation(conversation: seededConv)

        // Cold open into a fresh store + ChatViewModel.
        let store = IOSConversationStore(baseDirectory: directory, subagentConversationIDsProvider: { [] })
        await store.bootstrap()
        XCTAssertEqual(store.currentConversation?.id, conversationID)
        XCTAssertEqual(store.currentMessages.count, 80, "Cold open must load only the 80-node hot window")
        XCTAssertTrue(store.hasOlder(for: conversationID))

        let settings = SettingsStore(userDefaults: defaults)
        let shared = IOSSharedSettingsStore(userDefaults: defaults)
        let viewModel = ChatViewModel(settingsStore: settings, sharedSettings: shared, autoGenerateResponses: false)
        viewModel.conversationStore = store
        viewModel.reloadFromStore(reason: .initialLoad)

        let anchor1ID = ChatMessageProjector.messageId(for: fullMessages[120])
        let anchor2ID = ChatMessageProjector.messageId(for: fullMessages[60])
        var trackedFrames: [String: CGRect] = [:]
        NativeChatTimelineView.trackedMessageFrameIDsForTesting = [anchor1ID, anchor2ID]
        NativeChatTimelineView.onTrackedMessageFrameForTesting = { id, frame in
            trackedFrames[id] = frame
        }
        defer {
            NativeChatTimelineView.trackedMessageFrameIDsForTesting = []
            NativeChatTimelineView.onTrackedMessageFrameForTesting = nil
        }

        // Bind a real NativeChatTimelineView driven by viewModel.timelineUpdates.
        let workspaceStore = IOSWorkspaceStore(baseDirectory: directory.appendingPathComponent("ws", isDirectory: true))
        var latestViewport = ChatViewportState()
        var requestedVariantIndices: Set<Int> = []
        let timelineRoot = SqlitePagedTimelineHost(
            viewModel: viewModel,
            displaySetting: shared.displaySetting,
            generativeUiSetting: shared.snapshot.agentRuntime.generativeUi,
            workspaceStore: workspaceStore,
            onVariantRequested: { requestedVariantIndices.insert($0) },
            onViewportStateChange: { latestViewport = $0 }
        )
        let host = UIHostingController(rootView: timelineRoot)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousWindow = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        window.rootViewController = host
        window.makeKeyAndVisible()
        window.layoutIfNeeded()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previousWindow?.makeKey()
        }

        func awaitUntil(timeout: TimeInterval, _ predicate: () -> Bool) async -> Bool {
            let deadline = Date().addingTimeInterval(timeout)
            while Date() < deadline {
                if predicate() { return true }
                try? await Task.sleep(for: .milliseconds(40))
            }
            return predicate()
        }

        // Wait until entry settles at bottom AND progressive backfill (12 -> 60, i.e. startIndex == 20) finishes.
        let entrySettled = await awaitUntil(timeout: 6) {
            latestViewport.isAtBottom && latestViewport.isContentScrollable && requestedVariantIndices.contains(20)
        }
        XCTAssertTrue(entrySettled, "Progressive backfill must mount indices 20..<80 before history paging starts")
        try await Task.sleep(for: .milliseconds(250))
        let scrollView = try XCTUnwrap(Fixture.findScrollView(in: host.view))

        // Step 1: Scroll to top once to reveal the remaining 20 in-memory hot-window messages (startIndex 20 -> 0).
        let topOffset = -scrollView.adjustedContentInset.top
        scrollView.setContentOffset(CGPoint(x: 0, y: topOffset), animated: false)
        let revealedHotWindow = await awaitUntil(timeout: 5) {
            requestedVariantIndices.contains(0) && scrollView.contentOffset.y > topOffset + 100
        }
        XCTAssertTrue(revealedHotWindow, "First scroll-to-top must reveal the remaining in-memory hot-window messages (startIndex 20 -> 0)")
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(viewModel.messages.count, 80, "In-memory reveal must not yet hit SQLite")

        // Gate SQLite loads so we can capture the anchor message's exact laid-out minY at topOffset
        // right when the top boundary triggers, before the SQLite prepend commits.
        var sqlitePrependCount = 0
        var pendingGateContinuation: CheckedContinuation<Void, Never>?
        var gateArmed = false
        let originalHandler = viewModel.timelineUpdates.loadOlderPageHandler
        viewModel.timelineUpdates.loadOlderPageHandler = {
            sqlitePrependCount += 1
            if gateArmed {
                await withCheckedContinuation { continuation in
                    pendingGateContinuation = continuation
                }
            }
            return await originalHandler?() ?? 0
        }

        // Step 2: SQLite prepend #1 (80 -> 140 messages; anchor = first visible message of hot window).
        let heightBeforePrepend1 = scrollView.contentSize.height
        gateArmed = true
        scrollView.setContentOffset(CGPoint(x: 0, y: topOffset), animated: false)
        let triggeredPrepend1 = await awaitUntil(timeout: 4) {
            pendingGateContinuation != nil && trackedFrames[anchor1ID] != nil
        }
        XCTAssertTrue(triggeredPrepend1, "Scrolling to top at startIndex == 0 with hasOlder must trigger SQLite loadOlderPage")

        let anchorMinYBefore1 = try XCTUnwrap(trackedFrames[anchor1ID]?.minY)
        gateArmed = false
        pendingGateContinuation?.resume()
        pendingGateContinuation = nil

        let completedPrepend1 = await awaitUntil(timeout: 5) {
            viewModel.messages.count == 140 &&
                scrollView.contentSize.height > heightBeforePrepend1 + 100 &&
                scrollView.contentOffset.y > topOffset + 100
        }
        XCTAssertTrue(completedPrepend1, "Hitting startIndex == 0 with hasOlder must prepend 60 nodes from SQLite")
        try await Task.sleep(for: .milliseconds(350))

        let anchorMinYAfter1 = try XCTUnwrap(trackedFrames[anchor1ID]?.minY)
        XCTAssertEqual(
            anchorMinYAfter1,
            anchorMinYBefore1,
            accuracy: 0.5,
            "SQLite 前插保锚 0 跳动：锚点消息前插前后 minY 偏差必须 ≤ 0.5pt (before=\(anchorMinYBefore1), after=\(anchorMinYAfter1))"
        )
        XCTAssertEqual(sqlitePrependCount, 1, "顶部触顶单飞，只允许一次 SQLite 前插在途")
        XCTAssertTrue(store.hasOlder(for: conversationID))

        // Step 3: SQLite prepend #2 (140 -> 200 messages, reaching the very top where hasOlder becomes false).
        let heightBeforePrepend2 = scrollView.contentSize.height
        gateArmed = true
        scrollView.setContentOffset(CGPoint(x: 0, y: topOffset), animated: false)
        let triggeredPrepend2 = await awaitUntil(timeout: 4) {
            pendingGateContinuation != nil && trackedFrames[anchor2ID] != nil
        }
        XCTAssertTrue(triggeredPrepend2, "Second scroll to top must trigger final SQLite loadOlderPage")

        let anchorMinYBefore2 = try XCTUnwrap(trackedFrames[anchor2ID]?.minY)
        gateArmed = false
        pendingGateContinuation?.resume()
        pendingGateContinuation = nil

        let completedPrepend2 = await awaitUntil(timeout: 5) {
            viewModel.messages.count == 200 &&
                scrollView.contentSize.height > heightBeforePrepend2 + 100 &&
                scrollView.contentOffset.y > topOffset + 100
        }
        XCTAssertTrue(completedPrepend2, "Second SQLite prepend must load remaining 60 nodes to reach total 200")
        try await Task.sleep(for: .milliseconds(350))

        let anchorMinYAfter2 = try XCTUnwrap(trackedFrames[anchor2ID]?.minY)
        XCTAssertEqual(
            anchorMinYAfter2,
            anchorMinYBefore2,
            accuracy: 0.5,
            "最后一次 SQLite 前插（hasOlder 变 false 且顶部按钮消失）仍须保锚 ≤ 0.5pt (before=\(anchorMinYBefore2), after=\(anchorMinYAfter2))"
        )
        XCTAssertFalse(store.hasOlder(for: conversationID), "All 200 nodes loaded; hasOlder must now be false")
        XCTAssertEqual(sqlitePrependCount, 2)

        // Step 4: Scrolling to top once more after reaching top must NOT trigger any further load.
        scrollView.setContentOffset(CGPoint(x: 0, y: topOffset), animated: false)
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(sqlitePrependCount, 2, "到顶后再次触顶不得再触发前插请求")
        XCTAssertEqual(viewModel.messages.count, 200)
    }

    func testEpisodeBoundariesPreserveIncrementalTailAppendAndSkipUnloadedFacts() {
        let cache = NativeTimelineProjectionCache()
        let renderStateStore = ChatRenderStateStore()
        let contentHashCache = ChatRowContentHashCache()
        let messages = longConversation(turns: 50) // 100 messages (0..<100)

        func makeEpisodeBoundary(id: String, after message: UIMessage, title: String) -> ChatContextCompactBoundary {
            ChatContextCompactBoundary(
                id: id,
                afterMessageId: ChatMessageProjector.messageId(for: message),
                coveredMessageIds: [],
                state: ChatContextCompactState(
                    status: .completed,
                    summary: title,
                    updatedAt: Date(timeIntervalSince1970: 1_700_000_000),
                    customCompletedTitle: title
                ),
                isEpisodeBoundary: true
            )
        }

        let boundaries = [
            makeEpisodeBoundary(id: "ep-unloaded", after: messages[10], title: "未加载历史分段"),
            makeEpisodeBoundary(id: "ep-loaded", after: messages[65], title: "已加载历史分段"),
            makeEpisodeBoundary(id: "ep-tail", after: messages[99], title: "尾部之前分段")
        ]

        var hashedIndices = Set<Int>()
        let initial = cache.projection(
            messages: messages,
            event: .conversationLoaded,
            sourceRevision: 1,
            startIndex: 40,
            configurationIssue: nil,
            isGenerationActive: false,
            isLoading: false,
            isRecognizingImages: false,
            contextCompactState: .idle,
            contextCompactBoundaries: boundaries,
            viewportState: ChatViewportState(),
            displaySettingSignature: 1,
            generativeUiSettingSignature: 1,
            renderStateRevision: 0,
            reasoningLevelLabel: nil,
            streamedMessageIDs: [],
            renderStateStore: renderStateStore,
            variantInfoProvider: { _ in nil }
        ) { row, _ in
            hashedIndices.insert(row.index)
            return contentHashCache.contentHash(for: row)
        }

        XCTAssertEqual(hashedIndices, Set(40..<100), "Episode 分隔线不应迫使冷启动遍历未加载历史 0..<40")
        XCTAssertFalse(initial.entries.contains { $0.id == "context-compact-ep-unloaded" })
        XCTAssertTrue(initial.entries.contains { $0.id == "context-compact-ep-loaded" })
        XCTAssertTrue(initial.entries.contains { $0.id == "context-compact-ep-tail" })
        XCTAssertTrue(initial.entries.allSatisfy { !$0.isCompactedHistory })

        // Append a new user + assistant turn while Episode boundaries remain active.
        let appendedUser = makeUserMessage("新的一轮提问")
        let appendedAssistant = makeAssistantMessage(text: "新的一轮回复", finished: true)
        let extended = messages + [appendedUser, appendedAssistant]

        ChatRenderProbe.reset()
        ChatRenderProbe.enabled = true
        defer {
            ChatRenderProbe.enabled = false
            ChatRenderProbe.reset()
        }
        hashedIndices.removeAll()

        let updated = cache.projection(
            messages: extended,
            event: .userMessageAppended,
            sourceRevision: 2,
            startIndex: 40,
            configurationIssue: nil,
            isGenerationActive: false,
            isLoading: false,
            isRecognizingImages: false,
            contextCompactState: .idle,
            contextCompactBoundaries: boundaries,
            viewportState: ChatViewportState(),
            displaySettingSignature: 1,
            generativeUiSettingSignature: 1,
            renderStateRevision: 0,
            reasoningLevelLabel: nil,
            streamedMessageIDs: [],
            renderStateStore: renderStateStore,
            variantInfoProvider: { _ in nil }
        ) { row, _ in
            hashedIndices.insert(row.index)
            return contentHashCache.contentHash(for: row)
        }

        let incrementalHits = ChatRenderProbe.counts["projection:incremental-tail"]?.values.reduce(0, +) ?? 0
        let fullBuilds = ChatRenderProbe.counts["projection:full-build"]?.values.reduce(0, +) ?? 0
        XCTAssertEqual(incrementalHits, 1, "存在 Episode 分隔线时尾部追加必须命中 O(1) 增量快路径")
        XCTAssertEqual(fullBuilds, 0, "存在 Episode 分隔线时尾部追加不得退化为全量 build")
        XCTAssertTrue(hashedIndices.isSubset(of: Set(98..<102)), "增量尾部追加只能重算尾部回合，不得重算旧消息: \(hashedIndices)")

        let reference = NativeTimelineProjector.build(
            messages: extended,
            event: .userMessageAppended,
            contextCompactBoundaries: boundaries,
            displaySettingSignature: 1,
            generativeUiSettingSignature: 1,
            renderStateStore: renderStateStore,
            contentHashProvider: { row, _ in contentHashCache.contentHash(for: row) },
            startIndex: 40
        )
        XCTAssertEqual(updated.entries.map(\.id), reference.entries.map(\.id))
        XCTAssertEqual(updated.entries.map(\.index), reference.entries.map(\.index))
        XCTAssertEqual(updated.entries.map(\.isCompactedHistory), reference.entries.map(\.isCompactedHistory))
    }

    func testHistoryPrependKeepsInvariantChunkIDsAndReusesExistingFacts() {
        let cache = NativeTimelineProjectionCache()
        let renderStateStore = ChatRenderStateStore()
        let contentHashCache = ChatRowContentHashCache()

        // 163 total messages: initial hot window = last 80 (indices 83..<163),
        // prepend #1 = 60 messages (23..<83), prepend #2 = non-multiple-of-10 23 messages (0..<23).
        let allMessages = longConversation(turns: 81) + [makeUserMessage("最末尾单条提问")]
        XCTAssertEqual(allMessages.count, 163)
        let hotWindow = Array(allMessages[83..<163]) // 80 messages
        let existingEpisode = ChatContextCompactBoundary(
            id: "ep-hot",
            afterMessageId: ChatMessageProjector.messageId(for: hotWindow[40]),
            coveredMessageIds: [],
            state: ChatContextCompactState(
                status: .completed,
                summary: "热窗内分段",
                updatedAt: Date(timeIntervalSince1970: 1_700_000_100),
                customCompletedTitle: "热窗内分段"
            ),
            isEpisodeBoundary: true
        )

        cache.prepareDisplayTextsForWindowReset(messages: hotWindow, windowSize: hotWindow.count)
        let initialProjection = cache.projection(
            messages: hotWindow,
            event: .conversationLoaded,
            sourceRevision: 1,
            startIndex: 0,
            configurationIssue: nil,
            isGenerationActive: false,
            isLoading: false,
            isRecognizingImages: false,
            contextCompactState: .idle,
            contextCompactBoundaries: [existingEpisode],
            viewportState: ChatViewportState(),
            displaySettingSignature: 1,
            generativeUiSettingSignature: 1,
            renderStateRevision: 0,
            reasoningLevelLabel: nil,
            streamedMessageIDs: [],
            renderStateStore: renderStateStore,
            variantInfoProvider: { _ in nil }
        ) { row, _ in
            contentHashCache.contentHash(for: row)
        }
        let chunksBefore = cache.chunks(for: initialProjection)
        let chunkIDByMessageIDBefore: [String: String] = Dictionary(
            uniqueKeysWithValues: chunksBefore.flatMap { chunk in
                chunk.orderedMessageIDs.map { ($0, chunk.id) }
            }
        )
        let layoutSigByChunkIDBefore: [String: Int] = Dictionary(
            uniqueKeysWithValues: chunksBefore.map { ($0.id, $0.layoutSignature) }
        )
        let existingMessageIDs = Set(hotWindow.map(ChatMessageProjector.messageId(for:)))
        XCTAssertEqual(chunkIDByMessageIDBefore.count, 80)

        // Prepend #1: 60 older messages + 1 Episode divider inside the prepended page.
        let afterPage1Messages = Array(allMessages[23..<163]) // 140 messages
        let page1Episode = ChatContextCompactBoundary(
            id: "ep-page1",
            afterMessageId: ChatMessageProjector.messageId(for: afterPage1Messages[25]),
            coveredMessageIds: [],
            state: ChatContextCompactState(
                status: .completed,
                summary: "第一页历史分段",
                updatedAt: Date(timeIntervalSince1970: 1_700_000_050),
                customCompletedTitle: "第一页历史分段"
            ),
            isEpisodeBoundary: true
        )

        ChatRenderProbe.reset()
        ChatRenderProbe.enabled = true
        defer {
            ChatRenderProbe.enabled = false
            ChatRenderProbe.reset()
        }
        var hashedIDsOnPrepend1 = Set<String>()

        cache.prependHistory(messages: afterPage1Messages, prependedCount: 60, sourceRevision: 2)
        let displayFactsVisits = ChatRenderProbe.counts["display-facts:visit"]?.values.reduce(0, +) ?? 0
        XCTAssertEqual(displayFactsVisits, 60, "前插 60 条时只能为新前插的 60 条构建 display facts，不得重建既有 80 条")
        XCTAssertEqual(cache.chunkOriginOffset, -60)

        let projectionAfter1 = cache.projection(
            messages: afterPage1Messages,
            event: .historyPrepended,
            sourceRevision: 2,
            startIndex: 0,
            configurationIssue: nil,
            isGenerationActive: false,
            isLoading: false,
            isRecognizingImages: false,
            contextCompactState: .idle,
            contextCompactBoundaries: [page1Episode, existingEpisode],
            viewportState: ChatViewportState(),
            displaySettingSignature: 1,
            generativeUiSettingSignature: 1,
            renderStateRevision: 0,
            reasoningLevelLabel: nil,
            streamedMessageIDs: [],
            renderStateStore: renderStateStore,
            variantInfoProvider: { _ in nil },
            prependedCount: 60
        ) { row, _ in
            hashedIDsOnPrepend1.insert(row.messageId)
            return contentHashCache.contentHash(for: row)
        }

        let incrementalPrependHits = ChatRenderProbe.counts["projection:incremental-prepend"]?.values.reduce(0, +) ?? 0
        let fullBuilds = ChatRenderProbe.counts["projection:full-build"]?.values.reduce(0, +) ?? 0
        XCTAssertEqual(incrementalPrependHits, 1, "historyPrepended 必须命中增量前插快路径")
        XCTAssertEqual(fullBuilds, 0, "historyPrepended 不得退化为全量重建")
        XCTAssertTrue(
            hashedIDsOnPrepend1.isDisjoint(with: existingMessageIDs),
            "增量前插不得对既有 80 条消息重新计算 contentHash"
        )
        XCTAssertEqual(hashedIDsOnPrepend1.count, 60)

        let chunksAfter1 = cache.chunks(for: projectionAfter1)
        XCTAssertEqual(Set(chunksAfter1.map(\.id)).count, chunksAfter1.count, "前插后所有 chunk.id 必须唯一无碰撞")
        let chunkIDByMessageIDAfter1: [String: String] = Dictionary(
            uniqueKeysWithValues: chunksAfter1.flatMap { chunk in
                chunk.orderedMessageIDs.map { ($0, chunk.id) }
            }
        )
        for (messageID, oldChunkID) in chunkIDByMessageIDBefore {
            XCTAssertEqual(
                chunkIDByMessageIDAfter1[messageID],
                oldChunkID,
                "前插 60 条后既有消息 \(messageID) 的 chunk.id 必须 100% 保持不变"
            )
        }
        for chunk in chunksAfter1 where layoutSigByChunkIDBefore[chunk.id] != nil {
            XCTAssertEqual(
                chunk.layoutSignature,
                layoutSigByChunkIDBefore[chunk.id],
                "前插索引平移不应破坏既有 chunk(\(chunk.id)) 的 layoutSignature"
            )
        }

        let reference1 = NativeTimelineProjector.build(
            messages: afterPage1Messages,
            event: .historyPrepended,
            contextCompactBoundaries: [page1Episode, existingEpisode],
            displaySettingSignature: 1,
            generativeUiSettingSignature: 1,
            renderStateStore: renderStateStore,
            contentHashProvider: { row, _ in contentHashCache.contentHash(for: row) },
            startIndex: 0
        )
        XCTAssertEqual(projectionAfter1.entries.map(\.id), reference1.entries.map(\.id))
        XCTAssertEqual(projectionAfter1.entries.map(\.index), reference1.entries.map(\.index))
        XCTAssertEqual(projectionAfter1.entries.map(\.isAssistantContinuation), reference1.entries.map(\.isAssistantContinuation))

        // Prepend #2: non-multiple-of-10 partial final page (23 messages, total 163).
        cache.prependHistory(messages: allMessages, prependedCount: 23, sourceRevision: 3)
        XCTAssertEqual(cache.chunkOriginOffset, -83)
        let projectionAfter2 = cache.projection(
            messages: allMessages,
            event: .historyPrepended,
            sourceRevision: 3,
            startIndex: 0,
            configurationIssue: nil,
            isGenerationActive: false,
            isLoading: false,
            isRecognizingImages: false,
            contextCompactState: .idle,
            contextCompactBoundaries: [page1Episode, existingEpisode],
            viewportState: ChatViewportState(),
            displaySettingSignature: 1,
            generativeUiSettingSignature: 1,
            renderStateRevision: 0,
            reasoningLevelLabel: nil,
            streamedMessageIDs: [],
            renderStateStore: renderStateStore,
            variantInfoProvider: { _ in nil },
            prependedCount: 23
        ) { row, _ in
            contentHashCache.contentHash(for: row)
        }
        let chunksAfter2 = cache.chunks(for: projectionAfter2)
        XCTAssertEqual(Set(chunksAfter2.map(\.id)).count, chunksAfter2.count, "非 10 整数倍前插后 chunk.id 必须保持唯一无碰撞")
        let chunkIDByMessageIDAfter2: [String: String] = Dictionary(
            uniqueKeysWithValues: chunksAfter2.flatMap { chunk in
                chunk.orderedMessageIDs.map { ($0, chunk.id) }
            }
        )
        for (messageID, oldChunkID) in chunkIDByMessageIDBefore {
            XCTAssertEqual(chunkIDByMessageIDAfter2[messageID], oldChunkID)
        }

        // Conversation switch reset must clear chunkOriginOffset back to 0.
        cache.reset(forRevision: 4, preservingPreparedFacts: false)
        XCTAssertEqual(cache.chunkOriginOffset, 0)
    }
}

private struct SqlitePagedTimelineHost: View {
    let viewModel: ChatViewModel
    let displaySetting: DisplaySetting
    let generativeUiSetting: GenerativeUiSetting
    let workspaceStore: IOSWorkspaceStore
    let onVariantRequested: (Int) -> Void
    let onViewportStateChange: (ChatViewportState) -> Void

    var body: some View {
        NativeChatTimelineView(
            signal: viewModel.timelineStructuralSignal,
            timelineUpdates: viewModel.timelineUpdates,
            configurationIssue: nil,
            isGenerationActive: viewModel.isGenerationActive,
            isLoading: viewModel.isLoading,
            isRecognizingImages: false,
            contextCompactState: viewModel.contextCompactState,
            contextCompactBoundaries: viewModel.contextCompactBoundaries,
            followGeneration: true,
            displaySetting: displaySetting,
            generativeUiSetting: generativeUiSetting,
            reasoningLevelLabel: nil,
            workspaceStore: workspaceStore,
            scrollToBottomTrigger: 0,
            scrollToBottomSource: .button,
            messageAnchor: nil,
            currentConversationID: viewModel.currentConversationId?.toHexDashString(),
            messagesProvider: { viewModel.messages },
            variantInfoProvider: { index in
                onVariantRequested(index)
                return nil
            },
            onAction: { _ in },
            onViewportStateChange: onViewportStateChange,
            onDismissKeyboard: {}
        )
        .environment(\.scenePhase, .active)
    }
}
