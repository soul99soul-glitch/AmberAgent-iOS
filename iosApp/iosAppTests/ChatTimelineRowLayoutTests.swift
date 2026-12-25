import Combine
import Shared
import SwiftUI
import XCTest
@testable import SwiftStreamingMarkdown
@testable import iosApp

@MainActor
final class ChatTimelineRowLayoutTests: ChatNativeTimelineReplayTestCase {
    func testNextSendClearsFinalAssistantBubble() throws {
        let defaults = UserDefaults.standard
        let preference = IOSDisplayPreferenceKeys.replyDeliveryMode
        let previous = defaults.object(forKey: preference)
        defer {
            defaults.set(previous, forKey: preference)
            IOSChatRenderPreferences.shared.syncFromDefaults(defaults)
            NativeChatTimelineView.trackedMessageFrameIDsForTesting = []
            NativeChatTimelineView.onTrackedMessageFrameForTesting = nil
        }
        for mode in IOSChatReplyDeliveryMode.allCases {
            defaults.set(mode.rawValue, forKey: preference)
            IOSChatRenderPreferences.shared.syncFromDefaults(defaults)
            let assistantID = KotlinUuid.companion.random()
            let user = makeUserMessage("如果再多留一天，还有哪些地方适合慢慢逛？请按距离排一下。")
            let assistantMessageID = assistantID.toHexDashString()
            let userMessageID = user.id.toHexDashString()
            var frames = [String: CGRect]()
            NativeChatTimelineView.trackedMessageFrameIDsForTesting = [assistantMessageID, userMessageID]
            NativeChatTimelineView.onTrackedMessageFrameForTesting = { frames[$0] = $1 }
            // The next send starts a new ten-message chunk.
            let fixture = makeFixture(exclusiveWindow: true) {
                $0.currentConversationID = UUID().uuidString
                $0.messages = longConversation(turns: 4) + [makeUserMessage("安排周末行程")]
            }
            defer { fixture.tearDown() }
            let model = fixture.model
            let prefix = "第一天可以沿河散步。\n<amber-split/>\n"
            let last = String(repeating: "沿着河岸一直走，过桥后右转就能看到花园。", count: 6)
            model.isGenerationActive = true
            model.messages.append(makeAssistantMessage(id: assistantID, text: prefix + String(last.prefix(28)), finished: false))
            model.send(.streamDelta)
            pump(seconds: 0.55)
            model.messages[model.messages.count - 1] = makeAssistantMessage(id: assistantID, text: prefix + last, finished: true)
            model.send(.assistantStreamClosed)
            model.isGenerationActive = false
            model.send(.generationCompleted)
            pump(seconds: 0.05)
            ChatUserSendEntranceGate.arm("local-user:\(userMessageID)")
            model.messages.append(user)
            model.send(.userAppend)
            pump(seconds: 0.34)
            model.isGenerationActive = true
            model.activity = ChatTimelineActivity(
                anchorMessageID: userMessageID, hasAssistant: false,
                presentation: .activity(kind: .thinking, title: "正在思考", systemImage: "sparkles", tint: .amber),
                tool: nil, taskSlot: nil, plannedStages: [], stagePlanStartedUptime: nil,
                liveReasoningSummary: nil, tracksTaskLiveness: false, showsThought: false
            )
            XCTAssertTrue(pumpUntil(timeout: 2) {
                ScrollFrameProbe.paragraph(in: fixture.host.view, withPrefix: last) != nil
            })
            pump(seconds: 0.35)
            let paragraph = try XCTUnwrap(ScrollFrameProbe.paragraph(in: fixture.host.view, withPrefix: last))
            let bubbleBottom = paragraph.convert(paragraph.bounds, to: fixture.window).maxY + ChatLayout.assistantTextPadding
            let next = try XCTUnwrap(frames[userMessageID])
            let row = try XCTUnwrap(frames[assistantMessageID])
            XCTAssertEqual(next.minY - bubbleBottom, 14, accuracy: 1, mode.rawValue)
            XCTAssertEqual(next.minY - row.maxY, 14, accuracy: 1, mode.rawValue)
        }
    }

    func testLastBubbleReflowExtendsScrollRangeWithoutMessageChange() throws {
        let state = ContentState()
        let id = UUID().uuidString
        var bubble = CGRect.zero
        // A mounted child can resize without changing either production layout signature.
        let host = UIHostingController(rootView:
            ScrollView {
                Color.clear.frame(height: 1_200)
                ChatTimelineChunkLayout(chunkID: "tail", orderedMessageIDs: [id],
                                        layoutSignature: 1, containsLastMessage: true) {
                    VStack(spacing: 0) {
                        ChatTimelineRowLayout(messageID: id, tracksRowInvalidation: true,
                                              layoutSignature: 1, isLastMessage: true) {
                            ChatAssistantText { UpdatingRow(state: state) }
                                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { bubble = $0 }
                        }
                        .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .defaultScrollAnchor(.bottom)
            .safeAreaInset(edge: .bottom, spacing: 0) { Color.clear.frame(height: 120) }
        )
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
        XCTAssertTrue(pumpUntil(timeout: 1) { bubble.height > 0 })
        let scroll = try XCTUnwrap(Fixture.findScrollView(in: host.view))
        XCTAssertGreaterThan(scroll.contentSize.height, scroll.bounds.height)
        let oldHeight = scroll.contentSize.height
        let before = bubble
        state.text = String(repeating: "沿着河岸一直走，过桥后右转就能看到花园。", count: 6)
        XCTAssertTrue(pumpUntil(timeout: 1) { bubble.height > before.height + 50 })
        XCTAssertEqual(scroll.contentSize.height - oldHeight, bubble.height - before.height, accuracy: 1)
        XCTAssertEqual(bubble.maxY, before.maxY, accuracy: 1)
    }

    func testLateAssistantTextGrowthPreservesGapToNextUserAcrossChunks() throws {
        let state = ContentState()
        let id = UUID().uuidString
        var assistant = CGRect.zero
        var next = CGRect.zero
        let host = UIHostingController(rootView:
            VStack(spacing: 14) {
                ChatTimelineChunkLayout(chunkID: "chunk", orderedMessageIDs: [id]) {
                    VStack(spacing: 0) {
                        ChatTimelineRowLayout(messageID: id, tracksRowInvalidation: true) {
                            ChatAssistantText { UpdatingRow(state: state) }
                                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { assistant = $0 }
                        }
                        .fixedSize(horizontal: false, vertical: true)
                    }
                }
                ChatUserMessageRow { ChatUserBubble(text: "下一站去哪里？") }
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { next = $0 }
            }
            .padding(.horizontal, 16)
        )
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        XCTAssertTrue(pumpUntil(timeout: 1) { assistant.height > 0 && next.height > 0 })
        let before = assistant
        XCTAssertEqual(next.minY - before.maxY, 14, accuracy: 1)
        // Only the mounted child changes. Neither message ID nor layout signature changes.
        state.text = String(repeating: "沿着河岸一直走，过桥后右转就能看到花园。", count: 6)
        XCTAssertTrue(pumpUntil(timeout: 1) { assistant.height > before.height + 50 })
        XCTAssertEqual(next.minY - assistant.maxY, 14, accuracy: 1)
    }

    private final class ContentState: ObservableObject {
        @Published var text = "一行正文"
    }

    private struct UpdatingRow: View {
        @ObservedObject var state: ContentState
        var body: some View { Text(state.text).fixedSize(horizontal: false, vertical: true) }
    }

    private struct ComposerInsetTimelineHarness: View {
        @ObservedObject var model: HarnessModel
        let composerBottomInset: CGFloat
        let displaySetting: DisplaySetting
        let generativeUiSetting: GenerativeUiSetting
        let workspaceStore: IOSWorkspaceStore

        var body: some View {
            NativeChatTimelineView(
                signal: model.signal,
                timelineUpdates: model.timelineUpdates,
                configurationIssue: nil,
                isGenerationActive: model.isGenerationActive,
                usesIndependentTasks: model.usesIndependentTasks,
                activity: model.activity,
                isLoading: false,
                isRecognizingImages: false,
                contextCompactState: .idle,
                followGeneration: model.followGeneration,
                displaySetting: displaySetting,
                generativeUiSetting: generativeUiSetting,
                reasoningLevelLabel: nil,
                workspaceStore: workspaceStore,
                scrollToBottomTrigger: model.scrollToBottomTrigger,
                scrollToBottomSource: .button,
                messageAnchor: model.messageAnchor,
                currentConversationID: model.currentConversationID,
                messagesProvider: { [weak model] in model?.messages ?? [] },
                variantInfoProvider: { _ in nil },
                onAction: { _ in },
                onViewportStateChange: { [weak model] state in model?.recordViewport(state) },
                onDismissKeyboard: {}
            )
            .safeAreaInset(edge: .bottom, spacing: 0) {
                Color.clear.frame(height: composerBottomInset)
            }
        }
    }

    func testChildStateAndWidthChangesInvalidateMeasuredRowSize() async throws {
        let state = ContentState()
        let host = UIHostingController(rootView: ChatTimelineRowLayout { UpdatingRow(state: state) })
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 1_200)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        host.view.layoutIfNeeded()
        let proposal = CGSize(width: 300, height: 2_000)
        let short = host.sizeThatFits(in: proposal)
        XCTAssertEqual(host.sizeThatFits(in: proposal), short)

        // The child changes itself after mounting; the layout's input value stays identical.
        state.text = String(repeating: "异步正文继续增长，旧高度不能把内容裁掉。", count: 24)
        try await Task.sleep(for: .milliseconds(80))
        host.view.layoutIfNeeded()
        let long = host.sizeThatFits(in: proposal)
        XCTAssertGreaterThan(long.height, short.height + 100)
        let narrow = host.sizeThatFits(in: CGSize(width: 150, height: 2_000))
        XCTAssertGreaterThan(narrow.height, long.height)
        XCTAssertEqual(host.sizeThatFits(in: proposal), long)
    }

    func testVoiceTranscriptMovesNextRowAndCollapsesInPlace() throws {
        let clip = VoiceClip(url: URL.temporaryDirectory.appending(path: "sample.mp3"), seconds: 12,
                             transcript: String(repeating: "明天早上一起去河边走走吧。", count: 5))
        let voice = UIMessage(id: KotlinUuid.companion.random(), role: .assistant, parts: [try clip.part()],
            annotations: [], createdAt: chatNowLocalDateTime(), finishedAt: chatNowLocalDateTime(),
            modelId: nil, usage: nil, translation: nil)
        let next = makeAssistantMessage(text: "我在桥边等你。", finished: true)
        let id = voice.id.toHexDashString()
        let nextID = next.id.toHexDashString()
        var toggle: (() -> Void)?
        VoiceMessageBar.onToggleAvailableForTesting = { row, action in
            if row == id { toggle = action }
        }
        defer { VoiceMessageBar.onToggleAvailableForTesting = nil }
        let fixture = makeFixture(exclusiveWindow: true) {
            $0.currentConversationID = UUID().uuidString
            $0.messages = [makeUserMessage("明天去哪儿？"), voice, next]
        }
        defer { fixture.tearDown() }
        let layout = ChatTimelineRowLayoutInvalidation.self
        XCTAssertTrue(pumpUntil(timeout: 2) { toggle != nil && layout.placedRowBounds[nextID] != nil })
        pump(seconds: 0.45)
        let collapsed = try XCTUnwrap(layout.placedRowBounds[id])
        let initialY = try XCTUnwrap(layout.placedRowBounds[nextID]).minY
        try XCTUnwrap(toggle)()
        pump(seconds: 0.45)
        let expanded = try XCTUnwrap(layout.placedRowBounds[id])
        let nextY = try XCTUnwrap(layout.placedRowBounds[nextID]).minY
        XCTAssertGreaterThan(expanded.height - collapsed.height, 60)
        XCTAssertGreaterThanOrEqual(nextY, expanded.maxY - 1)
        XCTAssertEqual(nextY - initialY, expanded.height - collapsed.height, accuracy: 1)
        let image = UIGraphicsImageRenderer(bounds: fixture.window.bounds).image { _ in
            fixture.window.drawHierarchy(in: fixture.window.bounds, afterScreenUpdates: true)
        }
        let attachment = XCTAttachment(image: image)
        attachment.lifetime = .keepAlways
        add(attachment)
        try XCTUnwrap(toggle)()
        pump(seconds: 0.45)
        XCTAssertEqual(try XCTUnwrap(layout.placedRowBounds[id]).height, collapsed.height, accuracy: 1)
        XCTAssertEqual(try XCTUnwrap(layout.placedRowBounds[nextID]).minY, initialY, accuracy: 1)
    }

    func testInlineAutomationScreenshotExpansionPushesTheNextBubbleDownAndCollapsesInPlace() throws {
        ChatTimelineRowLayoutInvalidation.resetDebugGeometry()
        var toggleAlbum: (() -> Void)?
        ChatAutomationScreenshotAlbumView.onToggleAvailableForTesting = { _, toggle in
            toggleAlbum = toggle
        }
        defer {
            ChatAutomationScreenshotAlbumView.onToggleAvailableForTesting = nil
            ChatTimelineRowLayoutInvalidation.resetDebugGeometry()
        }

        let size = CGSize(width: 120, height: 240)
        let png = UIGraphicsImageRenderer(size: size).pngData { context in
            UIColor.systemTeal.setFill()
            context.fill(CGRect(origin: .zero, size: size))
        }
        let screenshot = UIMessagePart.Tool(toolCallId: "android-shot", toolName: "device_call",
            input: #"{"tool":"android_virtual_screen_screenshot"}"#,
            output: [UIMessagePart.Image(url: "data:image/png;base64,\(png.base64EncodedString())", metadata: nil)],
            approvalState: ToolApprovalState.Auto.shared, streamIndex: nil, metadata: nil)
        let screenshotMessage = UIMessage(id: KotlinUuid.companion.random(), role: .assistant,
            parts: [UIMessagePart.Text(text: "先取一张屏幕画面。", metadata: nil), screenshot],
            annotations: [], createdAt: chatNowLocalDateTime(), finishedAt: chatNowLocalDateTime(),
            modelId: nil, usage: nil, translation: nil)
        let nextMessage = makeAssistantMessage(text: "截图已返回，接着核对虚拟屏。", finished: true)
        let screenshotID = screenshotMessage.id.toHexDashString()
        let nextID = nextMessage.id.toHexDashString()
        let fixture = makeFixture(exclusiveWindow: true) {
            $0.currentConversationID = UUID().uuidString
            $0.messages = [makeUserMessage("看看屏幕"), screenshotMessage, nextMessage]
        }
        defer { fixture.tearDown() }
        XCTAssertTrue(pumpUntil(timeout: 2) {
            toggleAlbum != nil && ChatTimelineRowLayoutInvalidation.placedRowBounds[nextID] != nil
        })
        let collapsed = try XCTUnwrap(ChatTimelineRowLayoutInvalidation.placedRowBounds[screenshotID])
        let nextCollapsed = try XCTUnwrap(ChatTimelineRowLayoutInvalidation.placedRowBounds[nextID])

        try XCTUnwrap(toggleAlbum)()
        pump(seconds: 0.45)
        let expanded = try XCTUnwrap(ChatTimelineRowLayoutInvalidation.placedRowBounds[screenshotID])
        let nextExpanded = try XCTUnwrap(ChatTimelineRowLayoutInvalidation.placedRowBounds[nextID])
        XCTAssertGreaterThanOrEqual(expanded.height - collapsed.height, 204, "The row must reserve the full image height")
        XCTAssertGreaterThanOrEqual(nextExpanded.minY, expanded.maxY - 1)
        XCTAssertEqual(nextExpanded.minY - nextCollapsed.minY, expanded.height - collapsed.height, accuracy: 1)

        try XCTUnwrap(toggleAlbum)()
        pump(seconds: 0.45)
        XCTAssertEqual(try XCTUnwrap(ChatTimelineRowLayoutInvalidation.placedRowBounds[screenshotID]).height,
                       collapsed.height, accuracy: 1)
        XCTAssertEqual(try XCTUnwrap(ChatTimelineRowLayoutInvalidation.placedRowBounds[nextID]).minY,
                       nextCollapsed.minY, accuracy: 1)
    }

    func testCrossDeviceImageFileLoadsInlineAndResizesOnlyItsTimelineRow() throws {
        let router = IOSCrossDeviceCardActionRouter.shared
        let previousLoader = router.onLoadFile
        let (imageURLs, source) = AsyncStream<URL>.makeStream()
        let imageURL = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).jpg")
        defer {
            source.finish()
            router.onLoadFile = previousLoader
            ChatTimelineRowLayoutInvalidation.resetDebugGeometry()
            try? FileManager.default.removeItem(at: imageURL)
        }
        ChatTimelineRowLayoutInvalidation.resetDebugGeometry()
        let size = CGSize(width: 200, height: 400)
        try UIGraphicsImageRenderer(size: size).jpegData(withCompressionQuality: 0.8) { context in
            UIColor.systemTeal.setFill()
            context.fill(CGRect(origin: .zero, size: size))
        }.write(to: imageURL)

        func fileMessage(_ name: String, mimeType: String) -> UIMessage {
            ChatCrossDeviceCardMetadata.makeMessage(for: CrossDeviceCard(
                kind: .file, cardId: name, sourceDeviceId: "mac", sourceDeviceName: "Mac mini",
                title: name, status: .done, createdAt: 0,
                payload: .init(name: name, mimeType: mimeType, sizeBytes: 99_328, relayId: name)
            ))
        }
        let image = fileMessage("mac-screen.jpg", mimeType: "image/jpeg")
        let document = fileMessage("report.pdf", mimeType: "application/pdf")
        let imageID = image.id.toHexDashString()
        let documentID = document.id.toHexDashString()
        var requested: [String] = []
        router.onLoadFile = { card in
            requested.append(card.cardId)
            var iterator = imageURLs.makeAsyncIterator()
            return await iterator.next(isolation: #isolation)
        }

        let fixture = makeFixture(exclusiveWindow: true) {
            $0.currentConversationID = UUID().uuidString
            $0.messages = [makeUserMessage("看看 Mac 屏幕"), image, document]
        }
        defer { fixture.tearDown() }
        XCTAssertTrue(pumpUntil(timeout: 2) {
            ChatTimelineRowLayoutInvalidation.placedRowBounds[documentID] != nil
                && (fixture.scrollView?.contentSize.height ?? 0) > 0
        })
        let initialImage = try XCTUnwrap(ChatTimelineRowLayoutInvalidation.placedRowBounds[imageID])
        let initialDocument = try XCTUnwrap(ChatTimelineRowLayoutInvalidation.placedRowBounds[documentID])
        let scroll = try XCTUnwrap(fixture.scrollView)
        let initialContentHeight = scroll.contentSize.height
        source.yield(imageURL)
        source.finish()
        XCTAssertTrue(pumpUntil(timeout: 2) {
            (ChatTimelineRowLayoutInvalidation.placedRowBounds[imageID]?.height ?? 0) > initialImage.height + 100
                && scroll.contentSize.height > initialContentHeight + 100
        }, "The image must reserve space without tapping Open")
        let loadedImage = try XCTUnwrap(ChatTimelineRowLayoutInvalidation.placedRowBounds[imageID])
        let movedDocument = try XCTUnwrap(ChatTimelineRowLayoutInvalidation.placedRowBounds[documentID])
        XCTAssertEqual(requested, ["mac-screen.jpg"])
        XCTAssertEqual(loadedImage.height - initialImage.height, 250, accuracy: 1)
        XCTAssertEqual(scroll.contentSize.height - initialContentHeight, loadedImage.height - initialImage.height, accuracy: 1)
        XCTAssertEqual(movedDocument.height, initialDocument.height, accuracy: 1)
    }

    func testReturnedTaskCardAndMalformedJSONKeepTheNextMessageClear() throws {
        var toggleResult: (() -> Void)?
        IOSCrossDeviceCardView.onResultToggleAvailableForTesting = { _, toggle in toggleResult = toggle }
        defer {
            IOSCrossDeviceCardView.onResultToggleAvailableForTesting = nil
            ChatTimelineRowLayoutInvalidation.resetDebugGeometry()
        }

        let rows = (1...12).map { #"{"label":"项目 \#($0)","cells":["第 \#($0)项","主机、PC"]}"# }.joined(separator: ",")
        let valid = """
        已完成查询。
        ```task-ui
        {"version":1,"card_id":"remote-game-table","kind":"explore","goal":"游戏清单",
         "components":[{"id":"table","kind":"table","items":["名称","平台"],"rows":[\(rows)]}],
         "submit":{"label":"继续","intent":"continue"}}
        ```
        """
        let malformed = "```task-ui\n" + String(repeating: #"{"unrendered_raw_json":"不要展开到时间线"}"# + "\n", count: 300)

        for (detail, validCard) in [(valid, true), (malformed, false)] {
            toggleResult = nil
            ChatTimelineRowLayoutInvalidation.resetDebugGeometry()
            let result = ChatCrossDeviceCardMetadata.makeMessage(for: .init(
                kind: .result, cardId: "device-call:\(UUID())", sourceDeviceId: "mac",
                sourceDeviceName: "Mac mini", title: "查询游戏", status: .done, createdAt: 1,
                payload: .init(summary: String(detail.prefix(160)), detailText: detail)
            ))
            let next = makeUserMessage("然后呢")
            let resultID = result.id.toHexDashString()
            let nextID = next.id.toHexDashString()
            let fixture = makeFixture(exclusiveWindow: true) {
                $0.currentConversationID = UUID().uuidString
                $0.messages = [makeUserMessage("查询游戏"), result, next]
            }
            defer { fixture.tearDown() }
            XCTAssertTrue(pumpUntil(timeout: 3) {
                toggleResult != nil && ChatTimelineRowLayoutInvalidation.placedRowBounds[nextID] != nil
            })

            func bounds(_ id: String) throws -> CGRect {
                try XCTUnwrap(ChatTimelineRowLayoutInvalidation.placedRowBounds[id])
            }
            let collapsed = try bounds(resultID)
            let followingBefore = try bounds(nextID)
            try XCTUnwrap(toggleResult)()
            pump(seconds: 0.45)
            let expanded = try bounds(resultID)
            let followingAfter = try bounds(nextID)
            if validCard {
                XCTAssertGreaterThan(expanded.height, collapsed.height + 110, "The returned table must use the native card renderer")
            } else {
                XCTAssertLessThan(expanded.height, 260, "An unfinished task-ui block must have a compact error state")
            }
            XCTAssertGreaterThanOrEqual(followingAfter.minY, expanded.maxY - 1)
            XCTAssertEqual(followingAfter.minY - followingBefore.minY, expanded.height - collapsed.height, accuracy: 1)

            try XCTUnwrap(toggleResult)()
            pump(seconds: 0.45)
            XCTAssertEqual(try bounds(resultID).height, collapsed.height, accuracy: 1)
            XCTAssertEqual(try bounds(nextID).minY, followingBefore.minY, accuracy: 1)
        }
    }

    func testSubAgentResultCardAndConsecutiveReturnStackExpandWithoutBottomClipping() throws {
        ChatTimelineRowLayoutInvalidation.resetDebugGeometry()
        defer { ChatTimelineRowLayoutInvalidation.resetDebugGeometry() }

        let sharedSettings = IOSSharedSettingsStore(
            userDefaults: UserDefaults(suiteName: "SubAgentCardLayout-\(UUID().uuidString)")!
        )
        let workspaceStore = IOSWorkspaceStore(
            baseDirectory: FileManager.default.temporaryDirectory
                .appendingPathComponent("SubAgentCardLayout-\(UUID().uuidString)", isDirectory: true)
        )
        let model = HarnessModel()
        let composerInset: CGFloat = 116

        let longAssistantText = """
        ### 形态对比摘要

        - 轻量单机壳层：配置简单、启动快，适合单任务快速推进。
        - 多代理队列与审批编排：支持并发工作树隔离与任务审查，但状态概念更多。
        - 跨设备共享会话：强调多端同步与运行时接力，但部署链路最长。

        下面由两个并行子代理分别返回详细核查记录，你可以按需展开查看完整证据。
        """ + "\n\n" + (1...6).map { idx in
            "第 \(idx) 节补充说明：用于构建接近真实首屏高度的主回复上下文，确保后续子代理结果卡位于时间线底部区域。"
        }.joined(separator: "\n\n")

        let reportAlpha = """
        ## 调查结论一

        已完成第一组客户端形态核查，先说明边界再列出分项清单：
        """ + "\n\n" + (1...10).map { idx in
            "- **核查项 A\(idx)**：记录子代理返回的合成脱敏段落 \(idx)，包含多行折行描述以验证展开后卡片真实高度显著超过折叠胶囊高度。"
        }.joined(separator: "\n")

        let reportBeta = """
        ## 对比结论二

        已完成第二组编排与存储机制对比，关键差异如下：
        """ + "\n\n" + (1...10).map { idx in
            "- **对比项 B\(idx)**：记录第二张子代理结果卡的合成脱敏段落 \(idx)，用于验证连续结果合并为归队卡后，展开与收起时的行高及滚动范围。"
        }.joined(separator: "\n")

        let userMsg = makeUserMessage("请对比几类多智能体开发环境的定位与取舍")
        let assistantMsg = makeAssistantMessage(text: longAssistantText, finished: true)
        let card1Msg = IosMailboxMessageBridge.shared.makeMessage(
            authorThreadId: "/root/survey_worker_alpha",
            type: "FINAL_ANSWER",
            payload: reportAlpha
        )
        let card2Msg = IosMailboxMessageBridge.shared.makeMessage(
            authorThreadId: "/root/compare_worker_beta",
            type: "FINAL_ANSWER",
            payload: reportBeta
        )
        let card1ID = card1Msg.id.toHexDashString()
        let card2ID = card2Msg.id.toHexDashString()

        model.isGenerationActive = true
        model.messages = [userMsg, assistantMsg]
        model.send(.initialLoad)

        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousWindow = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        let host = UIHostingController(rootView: ComposerInsetTimelineHarness(
            model: model,
            composerBottomInset: composerInset,
            displaySetting: sharedSettings.displaySetting,
            generativeUiSetting: sharedSettings.snapshot.agentRuntime.generativeUi,
            workspaceStore: workspaceStore
        ))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            window.windowScene = nil
            previousWindow?.makeKey()
        }

        XCTAssertTrue(pumpUntil(timeout: 4.0) { model.latestViewport.isAtBottom })
        pump(seconds: 0.2)

        // Subagent Result 1 arrives and generation settles (matching real conversation flow).
        model.messages.append(card1Msg)
        model.send(.toolResultAppended)
        pump(seconds: 0.2)
        model.isGenerationActive = false
        model.send(.generationCompleted)
        pump(seconds: 0.3)
        host.view.layoutIfNeeded()

        let scrollView = try XCTUnwrap(Fixture.findScrollView(in: host.view))
        XCTAssertGreaterThanOrEqual(scrollView.adjustedContentInset.bottom, composerInset)

        func rowAllocatedFrame(for id: String) throws -> CGRect {
            let bounds = try XCTUnwrap(ChatTimelineRowLayoutInvalidation.placedRowBounds[id], "Missing row bounds for \(id)")
            return CGRect(x: 16 + bounds.minX, y: 12 + bounds.minY, width: bounds.width, height: bounds.height)
        }

        func cardRenderedFrame(for id: String) throws -> CGRect {
            let row = try rowAllocatedFrame(for: id)
            let size = try XCTUnwrap(ChatTimelineRowLayoutInvalidation.placedSubAgentCardSizes[id], "Missing card size for \(id)")
            return CGRect(x: row.minX, y: row.minY, width: size.width, height: size.height)
        }

        func scrollToMaximumBottomAndLayout() {
            host.view.setNeedsLayout()
            host.view.layoutIfNeeded()
            scrollView.layoutIfNeeded()
            let maxOffsetY = max(
                -scrollView.adjustedContentInset.top,
                scrollView.contentSize.height - scrollView.bounds.height + scrollView.adjustedContentInset.bottom
            )
            scrollView.setContentOffset(CGPoint(x: 0, y: maxOffsetY), animated: false)
            scrollView.layoutIfNeeded()
        }

        func visibleBottomAboveComposer() -> CGFloat {
            scrollView.contentOffset.y + scrollView.bounds.height - scrollView.adjustedContentInset.bottom
        }

        // Initial baseline: Card 1 starts collapsed (~44pt).
        let initialCard1Row = try rowAllocatedFrame(for: card1ID)
        let initialCard1Rendered = try cardRenderedFrame(for: card1ID)
        let initialContentHeight = scrollView.contentSize.height
        XCTAssertEqual(initialCard1Rendered.height, 44, accuracy: 1.0)
        XCTAssertEqual(initialCard1Row.height, initialCard1Rendered.height, accuracy: 1.0)

        // 1. Expand Card 1 while it is the bottom-most message (Symptom 1: bottom clipped behind composer).
        XCTAssertTrue(ChatTimelineRowLayoutInvalidation.toggleSubAgentCard(card1ID))
        pump(seconds: 0.45)
        host.view.layoutIfNeeded()
        scrollView.layoutIfNeeded()

        let expandedCard1Row = try rowAllocatedFrame(for: card1ID)
        let expandedCard1Rendered = try cardRenderedFrame(for: card1ID)
        XCTAssertGreaterThan(expandedCard1Rendered.height, 280, "展开后的子代理结果卡应渲染完整多段 Markdown 高度")
        XCTAssertEqual(
            expandedCard1Row.height,
            expandedCard1Rendered.height,
            accuracy: 1.0,
            "展开子代理结果卡后 ChatTimelineRowLayout 行高必须同步增长，不得停留在折叠高度 44pt"
        )
        let expectedCard1Growth = expandedCard1Rendered.height - initialCard1Rendered.height
        XCTAssertEqual(
            scrollView.contentSize.height - initialContentHeight,
            expectedCard1Growth,
            accuracy: 2.0,
            "UIScrollView.contentSize.height 必须包含展开后的完整增量高度"
        )
        scrollToMaximumBottomAndLayout()
        XCTAssertLessThanOrEqual(
            expandedCard1Rendered.maxY,
            visibleBottomAboveComposer() + 0.5,
            "最后一张展开的结果卡底部必须能够滚到输入栏 (safeAreaInset.bottom) 之上，不得被遮挡"
        )

        // Consecutive returns now share the first result's row.
        model.messages.append(card2Msg)
        model.send(.toolResultAppended)
        pump(seconds: 0.45)
        host.view.layoutIfNeeded()
        scrollView.layoutIfNeeded()

        // The stack bypasses the single-card row layout and may only get
        // placed once it is visible after the list shrinks.
        scrollToMaximumBottomAndLayout()
        XCTAssertTrue(pumpUntil(timeout: 2.0) {
            abs((ChatTimelineRowLayoutInvalidation.placedSubAgentCardSizes[card1ID]?.height ?? 0) - 44) <= 1
        })
        let collapsedStack = try XCTUnwrap(ChatTimelineRowLayoutInvalidation.placedSubAgentCardSizes[card1ID])
        let collapsedContentHeight = scrollView.contentSize.height
        XCTAssertNil(ChatTimelineRowLayoutInvalidation.placedRowBounds[card2ID])

        XCTAssertTrue(ChatTimelineRowLayoutInvalidation.toggleSubAgentCard(card1ID))
        pump(seconds: 0.45)
        host.view.layoutIfNeeded()
        scrollView.layoutIfNeeded()

        let expandedStack = try XCTUnwrap(ChatTimelineRowLayoutInvalidation.placedSubAgentCardSizes[card1ID])
        XCTAssertGreaterThan(expandedStack.height, 280)
        XCTAssertEqual(
            scrollView.contentSize.height - collapsedContentHeight,
            expandedStack.height - collapsedStack.height,
            accuracy: 2.0
        )

        scrollView.setContentOffset(CGPoint(x: 0, y: -scrollView.adjustedContentInset.top), animated: false)
        scrollView.layoutIfNeeded()
        scrollToMaximumBottomAndLayout()
        XCTAssertGreaterThanOrEqual(visibleBottomAboveComposer(), scrollView.contentSize.height - 0.5)

        XCTAssertTrue(ChatTimelineRowLayoutInvalidation.toggleSubAgentCard(card1ID))
        pump(seconds: 0.45)
        host.view.layoutIfNeeded()
        scrollView.layoutIfNeeded()
        let recollapsedStack = try XCTUnwrap(ChatTimelineRowLayoutInvalidation.placedSubAgentCardSizes[card1ID])
        XCTAssertEqual(recollapsedStack.height, 44, accuracy: 1.0)
        XCTAssertEqual(scrollView.contentSize.height, collapsedContentHeight, accuracy: 2.0)
    }

    func testVoiceCallSummaryCardExpandsAndCollapsesWithoutBottomClipping() throws {
        ChatTimelineRowLayoutInvalidation.resetDebugGeometry()
        var toggleSummary: (() -> Void)?
        VoiceCallSummaryCardView.onExpansionToggleAvailableForTesting = { callId, toggle in
            if callId == "call-layout-bottom" {
                toggleSummary = toggle
            }
        }
        defer {
            VoiceCallSummaryCardView.onExpansionToggleAvailableForTesting = nil
            ChatTimelineRowLayoutInvalidation.resetDebugGeometry()
        }

        let sharedSettings = IOSSharedSettingsStore(
            userDefaults: UserDefaults(suiteName: "VoiceSummaryCardLayout-\(UUID().uuidString)")!
        )
        let workspaceStore = IOSWorkspaceStore(
            baseDirectory: FileManager.default.temporaryDirectory
                .appendingPathComponent("VoiceSummaryCardLayout-\(UUID().uuidString)", isDirectory: true)
        )
        let model = HarnessModel()
        let composerInset: CGFloat = 116
        let callID = "call-layout-bottom"
        let cardMessageID = KotlinUuid.companion.random()

        func makeSummaryMessage(summaryPoints: [String], todos: [String], memories: [String]) -> UIMessage {
            let metadata = ChatVoiceCallMetadata.makeSummaryCardMetadata(
                callId: callID,
                durationSeconds: 325,
                turnCount: 14,
                previewLines: [
                    VoiceCallSummaryPreviewLine(speaker: .user, text: "帮我梳理下周的联调排期"),
                    VoiceCallSummaryPreviewLine(speaker: .assistant, text: "好的，已经按优先级整理好了。")
                ],
                summaryPoints: summaryPoints,
                extractedTodos: todos,
                extractedMemories: memories
            )
            return UIMessage(
                id: cardMessageID,
                role: .assistant,
                parts: [IosToolOutputJsonBridge.shared.textPart(text: "语音通话 · 05:25", metadata: metadata)],
                annotations: [],
                createdAt: chatNowLocalDateTime(),
                finishedAt: chatNowLocalDateTime(),
                modelId: nil,
                usage: nil,
                translation: nil
            )
        }

        let initialCardMsg = makeSummaryMessage(
            summaryPoints: [
                "确认下周三前完成真机语音纪要卡片展开与滚动边界验证，确保不会钻到浮层输入栏下面。",
                "梳理跨端任务同步与推送策略，保留各端独立发布节奏并优先补齐真机实测证据。",
                "周四下午与团队核对语音通话后台保活、断连重连及纪要提炼准确率指标，整理复盘清单。",
                "将会议待办自动归档到项目清单，并记录当前 iPhone 18 Pro 测试基线与版本信息。",
                "补充布局回归用例覆盖长纪要要点多行折行、待办与记忆标签展开及收起恢复全链路。"
            ],
            todos: ["周三前完成 iPhone 真机通话纪要展开验收", "整理跨端语音保活复盘文档"],
            memories: ["偏好克制简洁的卡片排版与零遮挡底部留白"]
        )
        let cardHexID = cardMessageID.toHexDashString()

        model.messages = longConversation(turns: 5) + [initialCardMsg]
        model.send(.initialLoad)

        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousWindow = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        let host = UIHostingController(rootView: ComposerInsetTimelineHarness(
            model: model,
            composerBottomInset: composerInset,
            displaySetting: sharedSettings.displaySetting,
            generativeUiSetting: sharedSettings.snapshot.agentRuntime.generativeUi,
            workspaceStore: workspaceStore
        ))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            window.windowScene = nil
            previousWindow?.makeKey()
        }

        XCTAssertTrue(pumpUntil(timeout: 4.0) {
            toggleSummary != nil && ChatTimelineRowLayoutInvalidation.placedRowBounds[cardHexID] != nil
        })
        pump(seconds: 0.2)
        host.view.layoutIfNeeded()

        let scrollView = try XCTUnwrap(Fixture.findScrollView(in: host.view))
        XCTAssertGreaterThanOrEqual(scrollView.adjustedContentInset.bottom, composerInset)

        func rowAllocatedFrame() throws -> CGRect {
            let bounds = try XCTUnwrap(ChatTimelineRowLayoutInvalidation.placedRowBounds[cardHexID])
            return CGRect(x: 16 + bounds.minX, y: 12 + bounds.minY, width: bounds.width, height: bounds.height)
        }

        func scrollToMaximumBottomAndLayout() {
            host.view.setNeedsLayout()
            host.view.layoutIfNeeded()
            scrollView.layoutIfNeeded()
            let maxOffsetY = max(
                -scrollView.adjustedContentInset.top,
                scrollView.contentSize.height - scrollView.bounds.height + scrollView.adjustedContentInset.bottom
            )
            scrollView.setContentOffset(CGPoint(x: 0, y: maxOffsetY), animated: false)
            scrollView.layoutIfNeeded()
        }

        func visibleBottomAboveComposer() -> CGFloat {
            scrollView.contentOffset.y + scrollView.bounds.height - scrollView.adjustedContentInset.bottom
        }

        let collapsedRow = try rowAllocatedFrame()
        let collapsedContentHeight = scrollView.contentSize.height

        try XCTUnwrap(toggleSummary)()
        pump(seconds: 0.45)
        host.view.layoutIfNeeded()
        scrollView.layoutIfNeeded()

        let expandedRow = try rowAllocatedFrame()
        let growth = expandedRow.height - collapsedRow.height
        XCTAssertGreaterThan(growth, 80, "展开多条长通话纪要后，行高必须显著增长")
        XCTAssertEqual(
            scrollView.contentSize.height - collapsedContentHeight,
            growth,
            accuracy: 2.0,
            "UIScrollView.contentSize.height 必须同步增长，避免卡片钻入底部输入框后方"
        )

        scrollToMaximumBottomAndLayout()
        XCTAssertLessThanOrEqual(
            expandedRow.maxY,
            visibleBottomAboveComposer() + 0.5,
            "展开后的底部通话纪要卡片必须能完整滚出到输入栏之上"
        )

        try XCTUnwrap(toggleSummary)()
        pump(seconds: 0.45)
        host.view.layoutIfNeeded()
        scrollView.layoutIfNeeded()

        let recollapsedRow = try rowAllocatedFrame()
        XCTAssertEqual(recollapsedRow.height, collapsedRow.height, accuracy: 1.0)
        XCTAssertEqual(scrollView.contentSize.height, collapsedContentHeight, accuracy: 2.0)
    }
}
