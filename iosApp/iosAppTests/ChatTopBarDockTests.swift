import SwiftUI
import UIKit
@preconcurrency import Shared
import XCTest
@testable import iosApp

@MainActor
final class ChatTopBarDockTests: XCTestCase {
    func testIdleSignalsResolveToHiddenZeroPixels() {
        let state = ChatTopBarDockState.resolve(signals: ChatTopBarDockSignals())
        XCTAssertEqual(state, .hidden)
        XCTAssertTrue(state.isHidden)
    }

    func testDockPriorityAndMutualExclusionWithAnOpenCard() {
        let approval = IOSPendingApprovalItem(
            id: "appr-1",
            kind: "tool_approval",
            toolCallId: "tc-1",
            toolName: "send_email",
            detail: "发送邮件",
            highRisk: false,
            riskLevel: "L2",
            requiresLocalApproval: false,
            createdAtMs: 1_000
        )
        let continuity = ChatTopBarContinuityCandidate(
            id: "handoff:h1",
            sourceDeviceId: "mac-1",
            sourceDeviceName: "MacBook Pro",
            sourcePlatform: "macos",
            title: "排查性能",
            whatJustHappened: "刚抓完快照",
            artifactCount: 1,
            memoryCount: 2,
            toolCount: 1,
            isRemoteRunning: true,
            supportsRemoteScreen: true,
            source: .checkpoint(
                IOSDeviceSessionCheckpoint(
                    deviceId: "mac-1",
                    deviceName: "MacBook Pro",
                    platform: "macos",
                    summary: "刚抓完快照",
                    updatedAtMs: 1_000,
                    expiresAtMs: 9_999_999_999_999
                )
            )
        )
        let dewdrop = ChatTopBarDewdropKind.screenshot(id: "shot-1")
        let whisper = ChatTopBarWhisperCandidate(
            id: "whisper:w1",
            title: "15 分钟后开会",
            summary: "准备会议材料",
            sourceLabel: "主动提醒",
            source: .voiceCallRecap(id: "voice-1", durationSeconds: 45, conversationId: nil)
        )
        let afterglow = ChatTopBarAfterglowCandidate(
            id: "afterglow:m-high",
            messageID: "m-high",
            previewSummary: "三套方案优缺点对比与排期建议",
            isSubAgentReport: false
        )
        let artifact = ChatTopBarOffscreenArtifact(
            id: "artifact:a1",
            title: "分析报告.html",
            source: ConversationArtifactIndex.Source(messageID: "m1", turn: 2, toolCallID: nil)
        )

        var signals = ChatTopBarDockSignals(
            pendingCrossDeviceApproval: approval,
            offscreenAskUserID: "question-1",
            isTakeoverActiveOutsideLiveControl: true,
            activeTakeoverLabel: "急停本机代操作",
            recoverableFailureID: "err-1",
            recoverableFailureReason: "触发限流",
            hasRetriedFailure: false,
            continuityCandidate: continuity,
            dewdrop: dewdrop,
            isUserTyping: false,
            whisperCandidate: whisper,
            afterglowCandidate: afterglow,
            offscreenArtifact: artifact
        )

        // 1. L1 Approval wins over all
        if case .approval(let id, _, let isCrossDevice, _) = ChatTopBarDockState.resolve(signals: signals) {
            XCTAssertEqual(id, "approval:appr-1")
            XCTAssertTrue(isCrossDevice)
        } else {
            XCTFail("Expected L1 cross-device approval")
        }

        // 2. Offscreen local ask_user wins when no cross-device approval
        signals.pendingCrossDeviceApproval = nil
        if case .approval(let id, _, let isCrossDevice, _) = ChatTopBarDockState.resolve(signals: signals) {
            XCTAssertEqual(id, "approval:ask_user:question-1")
            XCTAssertFalse(isCrossDevice)
        } else {
            XCTFail("Expected L1 local ask_user approval")
        }

        // 3. L1 Emergency Stop wins over Retry & L2/L3
        signals.offscreenAskUserID = nil
        if case .emergencyStop = ChatTopBarDockState.resolve(signals: signals) {
            // ok
        } else {
            XCTFail("Expected L1 emergency stop")
        }

        // 4. L1 Recoverable Retry wins over L2/L3
        signals.isTakeoverActiveOutsideLiveControl = false
        if case .retry(let id, _) = ChatTopBarDockState.resolve(signals: signals) {
            XCTAssertEqual(id, "retry:err-1")
        } else {
            XCTFail("Expected L1 retry")
        }

        // 5. L2 Cross-Device Continuity wins once failure already retried
        signals.hasRetriedFailure = true
        XCTAssertEqual(ChatTopBarDockState.resolve(signals: signals), .crossDeviceContinuity(continuity))

        // 6. L2 Dewdrop wins when continuity dismissed, and disappears while typing
        signals.continuityCandidate = nil
        XCTAssertEqual(ChatTopBarDockState.resolve(signals: signals), .dewdrop(dewdrop))
        signals.isUserTyping = true
        XCTAssertEqual(ChatTopBarDockState.resolve(signals: signals), .whisper(whisper))
        signals.isUserTyping = false
        signals.dewdrop = nil
        XCTAssertEqual(ChatTopBarDockState.resolve(signals: signals), .whisper(whisper))

        // 7. L2 Afterglow wins below whisper and above offscreenArtifact when not typing, and hides while typing
        signals.whisperCandidate = nil
        signals.isUserTyping = true
        XCTAssertEqual(ChatTopBarDockState.resolve(signals: signals), .offscreenArtifact(artifact), "Afterglow must hide while user is typing")
        signals.isUserTyping = false
        XCTAssertEqual(ChatTopBarDockState.resolve(signals: signals), .afterglow(afterglow))
        XCTAssertTrue(ChatTopBarPanel.whisper(whisper).blocksAfterglowCue)
        XCTAssertFalse(ChatTopBarPanel.afterglow(afterglow).blocksAfterglowCue)
        XCTAssertEqual(ChatTopBarDockState.resolve(signals: signals, suppressAfterglow: true), .offscreenArtifact(artifact))

        // 8. L3 Offscreen artifact wins when afterglow dismissed
        signals.afterglowCandidate = nil
        XCTAssertEqual(ChatTopBarDockState.resolve(signals: signals), .offscreenArtifact(artifact))

        // 9. Swipe-up dismissal hides cleanly to .hidden
        XCTAssertEqual(
            ChatTopBarDockState.resolve(signals: signals, dismissedIDs: [artifact.id]),
            .hidden
        )
    }

    func testRecoverableFailureClassificationCoversAuth429Network() {
        XCTAssertNotNil(ChatTopBarDynamicSignalController.recoverableFailureReason(from: "HTTP 429 Too Many Requests"))
        XCTAssertNotNil(ChatTopBarDynamicSignalController.recoverableFailureReason(from: "401 Unauthorized: invalid API key"))
        XCTAssertNotNil(ChatTopBarDynamicSignalController.recoverableFailureReason(from: "Network request timed out"))
        XCTAssertNil(ChatTopBarDynamicSignalController.recoverableFailureReason(from: "JSON schema validation failed"))
    }

    func testTrailingDockMaintainsSquareCircularGeometryAndMinHitTargetAcrossStates() {
        let continuity = ChatTopBarContinuityCandidate(
            id: "handoff:h-geom",
            sourceDeviceId: "mac-1",
            sourceDeviceName: "MacBook Pro",
            sourcePlatform: "macos",
            title: "几何验证",
            whatJustHappened: "正在运行",
            artifactCount: 0,
            memoryCount: 0,
            toolCount: 0,
            isRemoteRunning: true,
            supportsRemoteScreen: false,
            source: .checkpoint(
                IOSDeviceSessionCheckpoint(
                    deviceId: "mac-1",
                    deviceName: "MacBook Pro",
                    platform: "macos",
                    summary: "正在运行",
                    updatedAtMs: 1_000,
                    expiresAtMs: 9_999_999_999_999
                )
            )
        )
        let states: [ChatTopBarDockState] = [
            .approval(id: "appr-geom", label: "待确认", isCrossDevice: true, notice: nil),
            .crossDeviceContinuity(continuity),
            .dewdrop(.clipboard(changeCount: 7, isURL: false)),
            .dewdrop(.clipboard(changeCount: 8, isURL: true)),
            .dewdrop(.screenshot(id: "shot-geom")),
            .afterglow(ChatTopBarAfterglowCandidate(id: "afterglow:geom", messageID: "geom", previewSummary: "摘要", isSubAgentReport: false))
        ]
        for state in states {
            let dock = ChatTopBarTrailingDock(
                state: state,
                onTap: {},
                onDismiss: { _ in },
                onNewConversation: {}
            )
            let host = UIHostingController(rootView: dock)
            host.view.frame = CGRect(x: 0, y: 0, width: 120, height: 120)
            let fitting = host.sizeThatFits(in: CGSize(width: 120, height: 120))
            XCTAssertGreaterThanOrEqual(fitting.width, 44, "Hit target width must remain >= 44pt for \(state)")
            XCTAssertGreaterThanOrEqual(fitting.height, 44, "Hit target height must remain >= 44pt for \(state)")
            XCTAssertEqual(fitting.width, fitting.height, accuracy: 0.5, "Trailing dock button must remain a circle (square bounds), not an oval, for \(state)")
        }
    }

    func testLatestTurnOffscreenArtifactExcludesAutomationScreenshotsAndKeepsGeneratedImages() {
        let userMsg = UIMessage(
            id: KotlinUuid.companion.random(),
            role: MessageRole.user,
            parts: [UIMessagePart.Text(text: "多截几张看看微博", metadata: nil)],
            annotations: [],
            createdAt: chatNowLocalDateTime(),
            finishedAt: chatNowLocalDateTime(),
            modelId: nil,
            usage: nil,
            translation: nil
        )
        let shotTool = UIMessagePart.Tool(
            toolCallId: "shot-1",
            toolName: "device_screen_snapshot",
            input: "{}",
            output: [UIMessagePart.Image(url: "https://example.com/screen.png", metadata: nil)],
            approvalState: ToolApprovalState.Auto.shared,
            streamIndex: nil,
            metadata: nil
        )
        let shotMsg = UIMessage(
            id: KotlinUuid.companion.random(),
            role: MessageRole.assistant,
            parts: [shotTool],
            annotations: [],
            createdAt: chatNowLocalDateTime(),
            finishedAt: chatNowLocalDateTime(),
            modelId: nil,
            usage: nil,
            translation: nil
        )
        let shotMsgID = ChatMessageProjector.messageId(for: shotMsg)
        let shotIndex = ConversationArtifactIndex(
            images: [
                ConversationArtifactIndex.Image(
                    id: "img-shot-1",
                    url: "https://example.com/screen.png",
                    prompt: nil,
                    source: .init(messageID: shotMsgID, turn: 1, toolCallID: "shot-1")
                )
            ],
            files: [],
            webPages: []
        )
        XCTAssertNil(
            ChatView.latestTurnOffscreenArtifact(messages: [userMsg, shotMsg], index: shotIndex),
            "Automation/remote-screen process screenshots must not trigger the top-bar offscreen artifact dock"
        )

        let genTool = UIMessagePart.Tool(
            toolCallId: "gen-1",
            toolName: "generate_image",
            input: #"{"prompt":"sunset"}"#,
            output: [UIMessagePart.Image(url: "https://example.com/sunset.png", metadata: nil)],
            approvalState: ToolApprovalState.Auto.shared,
            streamIndex: nil,
            metadata: nil
        )
        let genMsg = UIMessage(
            id: KotlinUuid.companion.random(),
            role: MessageRole.assistant,
            parts: [genTool],
            annotations: [],
            createdAt: chatNowLocalDateTime(),
            finishedAt: chatNowLocalDateTime(),
            modelId: nil,
            usage: nil,
            translation: nil
        )
        let genMsgID = ChatMessageProjector.messageId(for: genMsg)
        let genIndex = ConversationArtifactIndex(
            images: [
                ConversationArtifactIndex.Image(
                    id: "img-gen-1",
                    url: "https://example.com/sunset.png",
                    prompt: "sunset",
                    source: .init(messageID: genMsgID, turn: 1, toolCallID: "gen-1")
                )
            ],
            files: [],
            webPages: []
        )
        let artifact = ChatView.latestTurnOffscreenArtifact(messages: [userMsg, shotMsg, genMsg], index: genIndex)
        XCTAssertEqual(artifact?.id, "artifact:img-gen-1")
        XCTAssertEqual(artifact?.source.toolCallID, "gen-1")
    }

    func testScrollTargetEntryIDResolvesToolImageAndCollapsedMembersToDirectMessageEntry() {
        let headMsg = UIMessage(
            id: KotlinUuid.companion.random(),
            role: MessageRole.assistant,
            parts: [UIMessagePart.Text(text: "头消息", metadata: nil)],
            annotations: [],
            createdAt: chatNowLocalDateTime(),
            finishedAt: chatNowLocalDateTime(),
            modelId: nil,
            usage: nil,
            translation: nil
        )
        let memberMsg = UIMessage(
            id: KotlinUuid.companion.random(),
            role: MessageRole.assistant,
            parts: [
                UIMessagePart.Tool(toolCallId: "call-img", toolName: "generate_image", input: "{}", output: [], approvalState: ToolApprovalState.Auto.shared, streamIndex: nil, metadata: nil),
                UIMessagePart.Tool(toolCallId: "call-file", toolName: "workspace_file_write", input: "{}", output: [], approvalState: ToolApprovalState.Auto.shared, streamIndex: nil, metadata: nil)
            ],
            annotations: [],
            createdAt: chatNowLocalDateTime(),
            finishedAt: chatNowLocalDateTime(),
            modelId: nil,
            usage: nil,
            translation: nil
        )
        let headID = ChatMessageProjector.messageId(for: headMsg)
        let memberID = ChatMessageProjector.messageId(for: memberMsg)

        let headEntry = NativeTimelineEntry(
            id: ChatTimelinePlanner.messageEntryIDPrefix + headID,
            kind: .message,
            messageId: headID,
            message: headMsg,
            role: .assistant,
            index: 0,
            isLastMessage: false,
            isStreaming: false,
            hasEverStreamed: false,
            canAnimateInsertion: false,
            renderer: nil,
            renderToken: "head",
            variantInfo: nil,
            renderState: nil,
            automationScreenshotGroup: .head(
                ChatAutomationScreenshotBatchSummary(
                    id: headID,
                    headMessageID: headID,
                    items: [],
                    isExpanded: false,
                    signature: 1
                )
            )
        )
        let collapsedMemberEntry = NativeTimelineEntry(
            id: ChatTimelinePlanner.messageEntryIDPrefix + memberID,
            kind: .message,
            messageId: memberID,
            message: memberMsg,
            role: .assistant,
            index: 1,
            isLastMessage: true,
            isStreaming: false,
            hasEverStreamed: false,
            canAnimateInsertion: false,
            renderer: nil,
            renderToken: "member",
            variantInfo: nil,
            renderState: nil,
            automationScreenshotGroup: .member(groupID: headID)
        )
        let normalEntry = NativeTimelineEntry(
            id: ChatTimelinePlanner.messageEntryIDPrefix + memberID,
            kind: .message,
            messageId: memberID,
            message: memberMsg,
            role: .assistant,
            index: 1,
            isLastMessage: true,
            isStreaming: false,
            hasEverStreamed: false,
            canAnimateInsertion: false,
            renderer: nil,
            renderToken: "normal",
            variantInfo: nil,
            renderState: nil
        )

        // Direct image/file tool anchors resolve to entry-level `"message-<id>"` (not nested tool/image IDs)
        let imageAnchor = ChatMessageAnchor(conversationID: "c1", messageID: memberID, toolCallID: "call-img")
        let fileAnchor = ChatMessageAnchor(conversationID: "c1", messageID: memberID, toolCallID: "call-file")
        XCTAssertEqual(
            NativeTimelineMessageAnchorPolicy.scrollTargetEntryID(for: imageAnchor, entries: [headEntry, normalEntry]),
            ChatTimelinePlanner.messageEntryIDPrefix + memberID
        )
        XCTAssertEqual(
            NativeTimelineMessageAnchorPolicy.scrollTargetEntryID(for: fileAnchor, entries: [headEntry, normalEntry]),
            ChatTimelinePlanner.messageEntryIDPrefix + memberID
        )
        // Collapsed group member resolves to its visible head entry `"message-<headID>"`
        XCTAssertEqual(
            NativeTimelineMessageAnchorPolicy.scrollTargetEntryID(for: imageAnchor, entries: [headEntry, collapsedMemberEntry]),
            ChatTimelinePlanner.messageEntryIDPrefix + headID
        )
    }

    func testDewdropMetadataOnlyDetectionAndIconMapping() {
        // Unchanged changeCount or typing produces nil
        XCTAssertNil(
            ChatTopBarDynamicSignalController.detectClipboardDewdrop(
                previousChangeCount: 5, currentChangeCount: 5, hasURLs: true, hasStrings: true, isUserTyping: false
            )
        )
        XCTAssertNil(
            ChatTopBarDynamicSignalController.detectClipboardDewdrop(
                previousChangeCount: 5, currentChangeCount: 6, hasURLs: true, hasStrings: true, isUserTyping: true
            )
        )

        let urlDewdrop = ChatTopBarDynamicSignalController.detectClipboardDewdrop(
            previousChangeCount: 5, currentChangeCount: 6, hasURLs: true, hasStrings: true, isUserTyping: false
        )
        XCTAssertEqual(urlDewdrop, .clipboard(changeCount: 6, isURL: true))
        XCTAssertEqual(urlDewdrop?.symbolName, "link")

        let textDewdrop = ChatTopBarDynamicSignalController.detectClipboardDewdrop(
            previousChangeCount: 6, currentChangeCount: 7, hasURLs: false, hasStrings: true, isUserTyping: false
        )
        XCTAssertEqual(textDewdrop, .clipboard(changeCount: 7, isURL: false))
        XCTAssertEqual(textDewdrop?.symbolName, "doc.on.clipboard")
        XCTAssertEqual(ChatTopBarDewdropKind.screenshot(id: "s1").symbolName, "camera.viewfinder")
    }

    func testLocalClipboardIntentClassifierAndNonAutoSendPrefills() {
        XCTAssertEqual(
            ChatTopBarDynamicSignalController.classifyClipboardText("https://developer.apple.com/documentation/swiftui"),
            .url
        )
        XCTAssertEqual(
            ChatTopBarDynamicSignalController.classifyClipboardText("明天下午 14:30 和产品对齐顶栏交互评审"),
            .schedule
        )
        XCTAssertEqual(
            ChatTopBarDynamicSignalController.classifyClipboardText(
                "Fatal error: Index out of range\nTraceback (most recent call last):\n  File \"main.py\", line 42"
            ),
            .codeOrError
        )
        XCTAssertEqual(
            ChatTopBarDynamicSignalController.classifyClipboardText(
                "Liquid Glass introduces a translucent material that reflects and refracts its surroundings across system controls."
            ),
            .foreignText
        )
        XCTAssertEqual(
            ChatTopBarDynamicSignalController.classifyClipboardText("今天把咖啡豆换成了深烘的，口感比上次厚重一些。"),
            .generalText
        )

        XCTAssertEqual(ChatTopBarDewdropIntent.url.primaryActionTitle, "速读划重点")
        XCTAssertEqual(ChatTopBarDewdropIntent.url.secondaryActionTitle, "填入输入框")
        XCTAssertEqual(ChatTopBarDewdropIntent.screenshot.primaryActionTitle, "提炼重点")
        XCTAssertEqual(ChatTopBarDewdropIntent.screenshot.secondaryActionTitle, "看图聊两句")
        XCTAssertEqual(ChatTopBarDewdropIntent.schedule.primaryActionTitle, "记成日程")
        XCTAssertEqual(ChatTopBarDewdropIntent.codeOrError.primaryActionTitle, "查根因")
        XCTAssertEqual(ChatTopBarDewdropIntent.foreignText.primaryActionTitle, "翻成人话")
        XCTAssertEqual(ChatTopBarDewdropIntent.generalText.primaryActionTitle, "帮我理重点")

        // Screenshot secondary action attaches image only with no forced prompt text
        XCTAssertNotNil(ChatTopBarDewdropIntent.screenshot.prefillText(rawText: nil, primary: true))
        XCTAssertNil(ChatTopBarDewdropIntent.screenshot.prefillText(rawText: nil, primary: false))
    }

    func testAfterglowHighInformationDetectionAndLifecycleTiming() async {
        let userMsg = UIMessage(
            id: KotlinUuid.companion.random(),
            role: MessageRole.user,
            parts: [UIMessagePart.Text(text: "帮我对比一下三个方案", metadata: nil)],
            annotations: [],
            createdAt: chatNowLocalDateTime(),
            finishedAt: chatNowLocalDateTime(),
            modelId: nil,
            usage: nil,
            translation: nil
        )
        let shortReply = UIMessage(
            id: KotlinUuid.companion.random(),
            role: MessageRole.assistant,
            parts: [UIMessagePart.Text(text: "好的，没问题。", metadata: nil)],
            annotations: [],
            createdAt: chatNowLocalDateTime(),
            finishedAt: chatNowLocalDateTime(),
            modelId: nil,
            usage: nil,
            translation: nil
        )
        XCTAssertNil(
            ChatTopBarDynamicSignalController.makeAfterglowCandidate(from: [userMsg, shortReply]),
            "Short casual replies must not trigger afterglow"
        )

        let structuredText = """
        我整理了三个可选方案的对比与落地步骤：
        1. 方案一：保持现有玻璃结构，直接用纯本地规则做剪贴板分类，优点是零延迟且不会触发权限弹窗。
        2. 方案二：在对话高信息量回复后延迟 1.2 秒温和浮现余韵按钮，12 秒无操作自动隐去。
        3. 方案三：把星星卡片改成活人小纸条，去掉机械模板前缀，交互上更自然克制。
        建议按以上清单逐步落地并在模拟器完成回归验证。
        """
        let highInfoReply = UIMessage(
            id: KotlinUuid.companion.random(),
            role: MessageRole.assistant,
            parts: [UIMessagePart.Text(text: structuredText, metadata: nil)],
            annotations: [],
            createdAt: chatNowLocalDateTime(),
            finishedAt: chatNowLocalDateTime(),
            modelId: nil,
            usage: nil,
            translation: nil
        )
        let candidate = ChatTopBarDynamicSignalController.makeAfterglowCandidate(from: [userMsg, highInfoReply])
        XCTAssertNotNil(candidate)
        XCTAssertEqual(candidate?.isSubAgentReport, false)

        // Subagent report message triggers afterglow immediately as a high-value return card
        let subAgentTool = UIMessagePart.Tool(
            toolCallId: "sub-1",
            toolName: "subagent_report",
            input: "{}",
            output: [UIMessagePart.Text(text: "核心结论：已完成竞品调研并整理出 3 条行动建议。", metadata: nil)],
            approvalState: ToolApprovalState.Auto.shared,
            streamIndex: nil,
            metadata: nil
        )
        let subAgentMsg = UIMessage(
            id: KotlinUuid.companion.random(),
            role: MessageRole.assistant,
            parts: [subAgentTool],
            annotations: [],
            createdAt: chatNowLocalDateTime(),
            finishedAt: chatNowLocalDateTime(),
            modelId: nil,
            usage: nil,
            translation: nil
        )
        let subAgentCandidate = ChatTopBarDynamicSignalController.makeAfterglowCandidate(from: [userMsg, subAgentMsg])
        XCTAssertNotNil(subAgentCandidate)
        XCTAssertEqual(subAgentCandidate?.isSubAgentReport, true)

        // Verify delayed reveal, immediate clear on typing, and auto-expiry
        let controller = ChatTopBarDynamicSignalController()
        let unwrapped = try! XCTUnwrap(candidate)
        controller.scheduleAfterglow(unwrapped, delaySeconds: 0.08, ttlSeconds: 0.5)
        XCTAssertNil(controller.activeAfterglow, "Afterglow must wait for reveal delay before appearing")
        try? await Task.sleep(for: .milliseconds(140))
        XCTAssertEqual(controller.activeAfterglow, unwrapped)

        // Typing clears afterglow immediately
        controller.noteUserTypingChanged(isTyping: true)
        XCTAssertNil(controller.activeAfterglow)

        // A new turn cancels a reveal that is still pending.
        controller.scheduleAfterglow(unwrapped, delaySeconds: 0.08)
        controller.noteUserSentMessage()
        try? await Task.sleep(for: .milliseconds(120))
        XCTAssertNil(controller.activeAfterglow)

        // Auto-expiry clears afterglow after TTL
        controller.scheduleAfterglow(unwrapped, delaySeconds: 0.0, ttlSeconds: 0.22)
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(controller.activeAfterglow, unwrapped)
        try? await Task.sleep(for: .milliseconds(250))
        XCTAssertNil(controller.activeAfterglow)
    }

    func testDewdropRefreshAndBackgroundInvalidateOldTimers() async throws {
        let controller = ChatTopBarDynamicSignalController()
        let first = ChatTopBarDewdropKind.screenshot(id: "first")
        let refreshed = ChatTopBarDewdropKind.screenshot(id: "refreshed")
        controller.armDewdrop(first, ttlSeconds: 0.2)
        let firstDeadline = try XCTUnwrap(controller.activeDewdropExpiresAt)
        try await Task.sleep(for: .milliseconds(40))

        controller.armDewdrop(first, ttlSeconds: 0.5)
        let refreshedDeadline = try XCTUnwrap(controller.activeDewdropExpiresAt)
        XCTAssertGreaterThan(refreshedDeadline, firstDeadline)
        try await Task.sleep(for: .milliseconds(220))
        XCTAssertEqual(controller.activeDewdrop, first)

        controller.armDewdrop(refreshed, ttlSeconds: 0.5)
        controller.dismiss(id: first.dismissID)
        XCTAssertEqual(controller.activeDewdrop, refreshed)

        controller.keepOpenedCardVisible(id: refreshed.dismissID)
        XCTAssertNil(controller.activeDewdropExpiresAt)
        XCTAssertEqual(controller.activeDewdrop, refreshed)
        controller.noteEnteredBackground()
        controller.noteReturnedToForeground(isUserTyping: false)
        XCTAssertNil(controller.activeDewdrop)
        XCTAssertNil(controller.activeDewdropExpiresAt)
    }

    func testDewdropArcScheduleAndSwipeDismissRubberBandPhysics() {
        let fullSchedule = ChatTopBarTrailingDock.dewdropCountdownArcSchedule(remainingSeconds: 18.0)
        XCTAssertEqual(fullSchedule.cleanDelay, 13.0, accuracy: 0.01)
        XCTAssertEqual(fullSchedule.arcDuration, 5.0, accuracy: 0.01)

        let lateSchedule = ChatTopBarTrailingDock.dewdropCountdownArcSchedule(remainingSeconds: 3.2)
        XCTAssertEqual(lateSchedule.cleanDelay, 0.0, accuracy: 0.01)
        XCTAssertEqual(lateSchedule.arcDuration, 3.2, accuracy: 0.01)

        // Below threshold: damped ~0.35x offset, scale between 1.0 and 0.84, not crossed
        let mid = ChatTopBarTrailingDock.swipeDismissMetrics(translation: CGSize(width: 0, height: -12), reduceMotion: false)
        XCTAssertEqual(mid.offsetY, -4.2, accuracy: 0.05)
        XCTAssertEqual(mid.scale, 0.92, accuracy: 0.01)
        XCTAssertFalse(mid.crossedThreshold)

        // At threshold (-24pt): scale hits 0.84 and crosses threshold
        let threshold = ChatTopBarTrailingDock.swipeDismissMetrics(translation: CGSize(width: 0, height: -24), reduceMotion: false)
        XCTAssertEqual(threshold.scale, 0.84, accuracy: 0.01)
        XCTAssertTrue(threshold.crossedThreshold)
        XCTAssertEqual(
            ChatTopBarTrailingDock.swipeDismissMetrics(translation: CGSize(width: 28, height: -24), reduceMotion: false),
            .identity
        )

        // Reduce motion: zero translation & scale, pure opacity fade + threshold detection
        let reduced = ChatTopBarTrailingDock.swipeDismissMetrics(translation: CGSize(width: 0, height: -24), reduceMotion: true)
        XCTAssertEqual(reduced.offsetY, 0)
        XCTAssertEqual(reduced.scale, 1.0)
        XCTAssertTrue(reduced.crossedThreshold)
        XCTAssertLessThan(reduced.opacity, 1.0)
    }

    func testHumanizedWhisperAndDeEngineeredContinuityCopy() {
        let proactiveEvent = IOSProactiveWhisperEvent(
            signalId: "sig-1",
            title: "下午天气转凉",
            summary: "傍晚可能会下小雨，出门记得带件外套。",
            markdownBody: nil,
            sourceLabel: "天气提醒",
            createdAtMs: 1_000
        )
        let whisper = ChatTopBarWhisperCandidate(
            id: "whisper:sig-1",
            title: proactiveEvent.title,
            summary: proactiveEvent.summary,
            sourceLabel: "天气提醒",
            source: .proactive(proactiveEvent)
        )
        let prefill = ChatTopBarDynamicSignalController.whisperContinuationPrefill(for: whisper)
        XCTAssertFalse(prefill.contains("聊聊刚才的提醒"), "Whisper continuation must not use robotic template prefixes")
        XCTAssertTrue(prefill.contains("下午天气转凉"))

        let continuity = ChatTopBarContinuityCandidate(
            id: "handoff:h-human",
            sourceDeviceId: "mac-1",
            sourceDeviceName: "Mac",
            sourcePlatform: "macos",
            title: "周末旅行攻略",
            whatJustHappened: "刚整理完行程草案",
            artifactCount: 3,
            memoryCount: 5,
            toolCount: 8,
            isRemoteRunning: false,
            supportsRemoteScreen: true,
            source: .checkpoint(
                IOSDeviceSessionCheckpoint(
                    deviceId: "mac-1",
                    deviceName: "Mac",
                    platform: "macos",
                    summary: "刚整理完行程草案",
                    updatedAtMs: 1_000,
                    expiresAtMs: 9_999_999_999_999
                )
            )
        )
        let sentence = ChatTopBarDynamicSignalController.continuityHumanSentence(for: continuity)
        XCTAssertTrue(sentence.contains("Mac"))
        XCTAssertTrue(sentence.contains("周末旅行攻略"))
        XCTAssertFalse(sentence.contains("份产物"))
        XCTAssertFalse(sentence.contains("条记忆"))
        XCTAssertFalse(sentence.contains("条工具"))
    }
}
