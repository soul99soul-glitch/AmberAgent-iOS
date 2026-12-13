import JavaScriptCore
@preconcurrency import Shared
import UIKit
import XCTest
@testable import iosApp

/// 锁住 2026-09-29 性能排查（见 `docs/reviews/2026-09-29-ios-performance-program.md`）修复的具体失效点，
/// 防止 SwiftUI 失效放大、主线程阻塞类问题回归。沿用 `IOSSettingsWiringTests` 的读源码断言风格：
/// 不跑 UI，只断言修复后的代码形态仍在，避免同类问题在不被察觉的情况下悄悄重新引入。
final class PerformanceHygieneTests: XCTestCase {

    private func source(_ relativePath: String) throws -> String {
        let testsDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let iosAppRoot = testsDir.deletingLastPathComponent()
        let fileURL = iosAppRoot.appendingPathComponent(relativePath)
        return try String(contentsOf: fileURL, encoding: .utf8)
    }

    /// 提取从 `startMarker` 所在行到其后第一个满足 `endMarker` 的行（不含）之间的片段，
    /// 用于把断言限定在具体的属性/方法体内，而不是整份文件。
    private func slice(of content: String, from startMarker: String, untilLineContaining endMarker: String) throws -> String {
        let lines = content.components(separatedBy: "\n")
        guard let startIndex = lines.firstIndex(where: { $0.contains(startMarker) }) else {
            XCTFail("未找到起始标记 \(startMarker)，源码结构可能已变化，需要更新测试定位。")
            return ""
        }
        let tailLines = lines[(startIndex + 1)...]
        let endOffset = tailLines.firstIndex(where: { $0.contains(endMarker) }) ?? lines.endIndex
        return lines[startIndex..<endOffset].joined(separator: "\n")
    }

    // MARK: - MessageBubbleView：环境注入必须可判等/身份稳定

    /// 曾经每次 body 求值都向 `.environment` 注入新建闭包（不可判等），导致所有可见消息的
    /// Markdown 与代码块随气泡重算而整体失效重建。现改为注入可判等的 messageID 与身份稳定的
    /// 静态 provider，这里锁住两处都没有退回闭包字面量。
    func testMessageBubbleViewInjectsIdentityStableEnvironmentValues() throws {
        let content = try source("iosApp/Chat/Message/MessageBubbleView.swift")

        XCTAssertFalse(
            content.contains(".environment(\\.chatArtifactCodeBlockPinAction"),
            "chatArtifactCodeBlockPinAction 曾每次 body 求值注入新建闭包，不可判等会让所有消息 Markdown 重建；应改注入可判等的 chatArtifactMessageID。"
        )
        XCTAssertTrue(
            content.contains("\\.swiftStreamingMarkdownCodeBlockHeaderAccessory"),
            "未找到 swiftStreamingMarkdownCodeBlockHeaderAccessory 环境键注入，流式代码块头部收纳入口可能被移除或改名。"
        )
        for file in ["iosApp/Chat/Rendering/Markdown/ChatAssistantMarkdownView.swift", "iosApp/ChatSubAgentResultCard.swift"] {
            XCTAssertTrue(
                try source(file).contains(".environment(\\.openURL, ChatMarkdownOpenURLPolicy.openURLAction)"),
                "\(file) 的 openURL 必须注入常量 ChatMarkdownOpenURLPolicy.openURLAction；每次新建的 OpenURLAction 不可判等，会让子树链接文本随重算失效。"
            )
        }
        XCTAssertTrue(
            content.contains("ChatCodeBlockHeaderAccessory.streamingHeaderProvider"),
            "swiftStreamingMarkdownCodeBlockHeaderAccessory 必须注入身份稳定的静态 provider（ChatCodeBlockHeaderAccessory.streamingHeaderProvider），退回闭包字面量会让代码块头部每次都判定环境变化。"
        )
    }

    // MARK: - ConversationActivityCenter：被观察的 notices 只整体发布

    /// 曾经对被 @Observable 观察的 `notices` 原地 `removeAll`/增删，哪怕结果无变化也会通知观察者，
    /// 导致聊天页整页重算。现在所有增删都在不受观察的 `workingNotices` 工作副本上进行，只有内容
    /// 真正变化时才整体写回 `notices`。锁住文件里不再出现裸的 `notices.`（`workingNotices.` 不受影响，
    /// 因为其中紧跟 `notices` 的是大写 N，不匹配小写字面量）。
    func testConversationActivityCenterNoticesOnlyMutatedAsWorkingCopy() throws {
        let code = try source("iosApp/ConversationActivityCenter.swift")
            .components(separatedBy: "\n")
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .joined(separator: "\n")

        XCTAssertFalse(
            code.contains("notices."),
            "notices 是被 @Observable 观察的属性，分步增删必须经 workingNotices 工作副本再整体发布；直接出现 notices. 说明有代码在原地修改被观察属性，会在无实际变化时也触发聊天页整页重算。"
        )
    }

    // MARK: - CouncilChatRuntimeView：首页 body 路径不读盘解码整份存档

    /// 曾经首页 `homeResumeContext` 在 body 读取路径里 `archiveStore.load(taskId:)`，读盘并解码整份
    /// 存档只为判断“是否存在可续任务”。现改为 `archiveStore.exists(taskId:)`。其余方法（如恢复中断任务）
    /// 仍然需要真正 load，因此断言限定在 homeResumeContext 这个计算属性片段内。
    func testHomeResumeContextDoesNotLoadFullArchive() throws {
        let content = try source("iosApp/Council/CouncilChatViewModel.swift")
        let body = try slice(
            of: content,
            from: "var homeResumeContext: CouncilHomeResumeContext?",
            untilLineContaining: "func recoverInterruptedTasks"
        )

        XCTAssertTrue(
            body.contains("archiveStore.exists(taskId:"),
            "homeResumeContext 应通过 archiveStore.exists(taskId:) 判断是否有可续任务，不读盘解码。"
        )
        XCTAssertFalse(
            body.contains("archiveStore.load("),
            "homeResumeContext 在首页 body 读取路径里调用 archiveStore.load 会读盘并解码整份存档，只为判断是否存在就付出全量反序列化代价。"
        )
    }

    // MARK: - ChatView：顶栏摘要判据不读原始 messages 集合

    /// 曾经聊天顶栏在 body 读取路径里直接读 `viewModel.messages`（流式高频变化的原始集合）计算回顾
    /// 状态，现改为读取可判等的 `ChatListSummarySnapshot` 投影（`chatListSummary`）。`topBar` 里仍有
    /// `onLocateSnippet`/`onLocateArtifact` 等点击闭包读取 viewModel.messages，那是事件路径、不受 body
    /// 重算频率约束，因此断言只限定在 recapEligible/recapStale 两个实参片段内。
    func testTopBarRecapArgumentsDoNotReadRawMessages() throws {
        let content = try source("iosApp/ChatView.swift")

        guard let eligibleRange = content.range(of: "recapEligible:") else {
            XCTFail("未找到 recapEligible: 实参，ChatTopBarView 调用点结构可能已变化。")
            return
        }
        let eligibleLineEnd = content[eligibleRange.upperBound...].firstIndex(of: "\n") ?? content.endIndex
        let eligibleArgument = content[eligibleRange.upperBound..<eligibleLineEnd]
        XCTAssertFalse(
            eligibleArgument.contains("viewModel.messages"),
            "recapEligible 曾直接读 viewModel.messages 判定是否可回顾，应改读 chatListSummary 投影，否则顶栏会随每次流式增量重算。"
        )

        guard let staleRange = content.range(of: "recapStale:") else {
            XCTFail("未找到 recapStale: 实参，ChatTopBarView 调用点结构可能已变化。")
            return
        }
        let staleTailStart = staleRange.upperBound
        let staleClosureEnd = content[staleTailStart...].range(of: "} ?? false,")?.upperBound ?? content.endIndex
        let staleArgument = content[staleTailStart..<staleClosureEnd]
        XCTAssertFalse(
            staleArgument.contains("viewModel.messages"),
            "recapStale 曾直接读 viewModel.messages 判定回顾是否过期，应改读 chatListSummary 的 messageIDs/lastMessageID 投影，否则顶栏会随每次流式增量重算。"
        )
    }

    func testChildTimelineAndCopyActionsUseTheirDisplayBoundaries() throws {
        let child = try source("iosApp/SubAgentConversationView.swift")
        XCTAssertTrue(child.contains("@State private var timelineUpdates: ChatTimelineUpdates"))
        XCTAssertTrue(child.contains("timelineUpdates: timelineUpdates"), "Native must use the child's prepared event owner")
        let load = try slice(of: child, from: "private func loadMessages()", untilLineContaining: "private func handleAction")
        XCTAssertTrue(load.contains("timelineUpdates.publish("))
        XCTAssertFalse(child.contains("chatViewModel?.timelineUpdates"))
        let bubble = try source("iosApp/Chat/Message/MessageBubbleView.swift")
        XCTAssertTrue(bubble.contains("UIPasteboard.general.string = MessageBubbleView.copyText(for: message)"))
    }

    func testTimelineActivityConsumesSummaryInsteadOfRawMessages() throws {
        let content = try source("iosApp/Chat/Presentation/ChatViewScreenSignals.swift")
        let activity = try slice(of: content, from: "var currentTimelineActivity:", untilLineContaining: "var pendingUserGateRequestID:")
        XCTAssertFalse(activity.contains("viewModel.messages"))
        XCTAssertTrue(activity.contains("chatListSummary"))
    }

    func testMessageBubbleDoesNotDecodeOrSanitizeProtocolEnvelopesDuringRendering() throws {
        let content = try source("iosApp/Chat/Message/MessageBubbleView.swift")
        XCTAssertFalse(content.contains("sanitizeAssistantDisplayTextIfEnvelope("))
        XCTAssertFalse(content.contains("userFacingMailboxDisplayText("))
        XCTAssertFalse(content.contains("extractUserFacingResult("))
        XCTAssertFalse(content.contains("JSONSerialization"))
        for path in [
            "iosApp/Chat/Timeline/Projection/NativeTimelineProjection.swift",
            "iosApp/Chat/Timeline/Projection/ChatMessageProjection.swift",
            "iosApp/Chat/Timeline/ChatRenderState.swift"
        ] {
            XCTAssertFalse(try source(path).contains("IOSSubAgentOutputProjection.displayTexts(in:"),
                           "Body-side projection/live-tail initialization must not decode envelopes either")
        }
        XCTAssertTrue(try source("iosApp/Chat/Timeline/ChatTimelineUpdates.swift").contains("projectionCache.prepareDisplayTexts(messages: messages)"))
    }

    // MARK: - ChatViewModel：工具可用性判断不探测系统权限

    /// 工具是否暴露只取决于用户设置的能力策略（permissionPolicy(capabilityId:)），不得调用
    /// permissionsStatus() 逐个探测系统权限——那是同步系统查询，曾出现在发送路径上阻塞主线程。
    /// 注释里提及 permissionsStatus() 作为反面说明是允许的，这里只检查非注释代码行里没有真实调用。
    func testChatViewModelDoesNotProbeSystemPermissionsForToolAvailability() throws {
        let content = try source("iosApp/Chat/Generation/ChatGenerationRequestBuilder.swift")
        let codeLines = content
            .components(separatedBy: "\n")
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }

        let offendingLines = codeLines.filter { $0.contains("permissionsStatus()") }
        XCTAssertTrue(
            offendingLines.isEmpty,
            "工具可用性判断不得调用 permissionsStatus() 逐个探测系统权限（应使用 permissionPolicy(capabilityId:)），命中行：\(offendingLines)"
        )
    }

    // MARK: - MarkdownView：AmberTableLayout 必须自定义 updateCache

    /// SwiftUI 的 Layout 协议默认 updateCache 会在每次布局都重新调用 makeCache 整表重测。
    /// AmberTableLayout 按内容指纹 + 子视图数量复用缓存，这里锁住 updateCache 仍被显式实现。
    func testAmberTableLayoutImplementsUpdateCache() throws {
        let layout = try slice(
            of: try source("iosApp/MarkdownView.swift"),
            from: "struct AmberTableLayout: Layout",
            untilLineContaining: "struct AmberMarkdownView"
        )

        XCTAssertTrue(
            layout.contains("func updateCache("),
            "AmberTableLayout 必须实现 updateCache，否则 SwiftUI 默认实现会在每次布局都重新调用 makeCache，导致历史区任意一行动画都触发所有表格整表重测。"
        )
    }

    // MARK: - Wave 1 / Wave 2 性能防回归红线

    /// 1. 禁止在 iOS 26+ 分支中将 `.ultraThinMaterial` 与 `.glassEffect` 同处叠加（双 CABackdropLayer 采样）。
    func testNoDoubleGlassMaterialWithGlassEffectOnIOS26() throws {
        let glassFiles = [
            "iosApp/ChatActivityIslandView.swift",
            "iosApp/Navigation/AmberPersonaMedallionView.swift",
            "iosApp/ComposerDockComponents.swift",
            "iosApp/ChatArtifactShelfStrip.swift",
            "iosApp/ChatComposerViews.swift",
            "iosApp/Navigation/AmberDuetChrome.swift",
        ]
        for path in glassFiles {
            let content = try source(path)
            let segments = content.components(separatedBy: "if #available(iOS 26.0, *) {")
            XCTAssertGreaterThan(segments.count, 1, "\(path) 应包含 iOS 26 玻璃分支")
            for segment in segments.dropFirst() {
                let ios26Branch = segment.components(separatedBy: "} else {").first ?? segment
                let codeOnly = ios26Branch
                    .components(separatedBy: "\n")
                    .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
                    .joined(separator: "\n")
                if codeOnly.contains(".glassEffect(") {
                    XCTAssertFalse(
                        codeOnly.contains(".ultraThinMaterial"),
                        "\(path) 的 iOS 26+ 分支不得同时叠加 .ultraThinMaterial 与 .glassEffect，避免双层 CABackdropLayer 实时采样。"
                    )
                }
            }
        }
    }

    /// 2. 普通前台生成只预热一次，结束时释放。
    @MainActor
    func testBackgroundKeepAlivePrewarmsOnceWhileForeground() {
        final class ForegroundAudioSpy: BackgroundAudioKeepAliveControlling {
            var isActive = false
            var isStartingOrActive: Bool { isActive }
            var startCount = 0
            func start() {
                startCount += 1
                isActive = true
            }
            func stop() {
                isActive = false
            }
        }
        final class ForegroundLocationSpy: BackgroundLocationKeepAliveControlling {
            var isActive = false
            func setNeeded(_ needed: Bool) { isActive = needed }
        }

        let audio = ForegroundAudioSpy()
        let location = ForegroundLocationSpy()
        let keepAlive = BackgroundGenerationKeepAlive(
            beginBackgroundTask: { _, _ in UIBackgroundTaskIdentifier(rawValue: 1) },
            endBackgroundTask: { _ in },
            submitTaskRequest: { _ in },
            cancelTaskRequest: { _ in },
            registerLaunchHandler: { _, _ in true },
            isApplicationForeground: { true },
            audioKeepAlive: audio,
            locationKeepAlive: location,
            isAudioKeepAliveEnabled: { true }
        )
        keepAlive.begin("fg-hygiene", title: "Amber", subtitle: "Running", submitSystemTask: false, allowsAudioLeg: true)
        keepAlive.refreshAudioKeepAlive()
        XCTAssertTrue(audio.isActive)
        XCTAssertEqual(audio.startCount, 1)
        keepAlive.end("fg-hygiene")
        XCTAssertFalse(audio.isActive)
        XCTAssertFalse(location.isActive)
    }

    /// 3. ChatViewModel.currentConversationId 与 conversationTitleForIsland 只读细粒度属性，不订阅整份会话或 revision。
    func testChatViewModelAndIslandReadNarrowConversationProperties() throws {
        let vm = try source("iosApp/ChatViewModel.swift")
        let idSlice = try slice(
            of: vm,
            from: "var currentConversationId: KotlinUuid?",
            untilLineContaining: "var currentKernelRunId:"
        )
        XCTAssertTrue(idSlice.contains("conversationStore?.currentConversationID"))
        XCTAssertFalse(idSlice.contains("currentConversation?.id"))

        let signals = try source("iosApp/Chat/Presentation/ChatViewScreenSignals.swift")
        let titleSlice = try slice(
            of: signals,
            from: "var conversationTitleForIsland: String",
            untilLineContaining: "func compactIslandText("
        )
        XCTAssertFalse(titleSlice.contains("conversationStore.currentRevision"))
        XCTAssertFalse(titleSlice.contains("conversationStore.currentConversation?.title"))
        XCTAssertTrue(titleSlice.contains("conversationStore.currentTitle"))

        let dock = try source("iosApp/Chat/Presentation/ChatView+TopBarDynamicDock.swift")
        XCTAssertTrue(dock.contains("isUserTyping: viewModel.hasDraftText"))
        XCTAssertFalse(dock.contains("isUserTyping: !viewModel.inputText.isEmpty"))
    }

    /// 4. IOSJsSandboxEngine 每次执行结束后 JSContext 与 JSVirtualMachine 弱引用均归零释放（无循环引用泄漏）。
    func testJsSandboxEngineReleasesJSContextAndVirtualMachineAfterEvaluate() async {
        final class WeakBox: @unchecked Sendable {
            weak var context: JSContext?
            weak var vm: JSVirtualMachine?
        }
        let weakBox = WeakBox()
        IOSJsSandboxEngine.onContextCreatedForTesting = { context, vm in
            weakBox.context = context
            weakBox.vm = vm
        }
        defer { IOSJsSandboxEngine.onContextCreatedForTesting = nil }

        let tools = IOSJsSandboxTools(
            availableToolNames: ["echo"],
            hostCall: { _, args in args }
        )
        let store = IOSJsSandboxStore(
            load: { _ in nil },
            store: { _, _ in nil }
        )
        let jev = IOSJsSandboxJev(askBatch: { _ in "[]" })

        let engine = IOSJsSandboxEngine()
        let result = await engine.evaluate(
            code: "console.log('hi'); 40 + 2;",
            timeoutMs: 2_000,
            maxOutputChars: 1_024,
            tools: tools,
            store: store,
            jev: jev
        )
        if case .success(let value, _) = result {
            XCTAssertEqual(value, "42")
        } else {
            XCTFail("Expected successful JS evaluation, got \(result)")
        }

        // Allow the serial evaluation queue to unwind its autoreleasepool completely.
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertNil(weakBox.context, "JSContext 必须在 evaluate 结束后立即释放，禁止闭包强捕获循环引用")
        XCTAssertNil(weakBox.vm, "JSVirtualMachine 必须在 evaluate 结束后立即释放")
    }

    /// 5. ChatPreparedMessageIdentityCache 与 chatToolOutputAnalysisCache 不强留过期尾消息且响应内存告警清空。
    @MainActor
    func testPreparedMessageIdentityCacheAndToolOutputCacheEvictAndClearOnMemoryPressure() throws {
        // 源码锁：ChatMessageContentIdentity 必须弱引用 UIMessage（不能强钉过期流式快照），
        // 且 ChatTimelineUpdates 必须在替换流式尾消息与切换会话时即时驱逐/清空缓存。
        let hashCacheSource = try source("iosApp/Chat/Timeline/ChatRowContentHashCache.swift")
        let identitySlice = try slice(
            of: hashCacheSource,
            from: "struct ChatMessageContentIdentity",
            untilLineContaining: "final class ChatRowContentHashCache"
        )
        XCTAssertTrue(identitySlice.contains("weak var message: UIMessage?"))
        XCTAssertFalse(identitySlice.contains("let message: UIMessage"))

        let updatesSource = try source("iosApp/Chat/Timeline/ChatTimelineUpdates.swift")
        XCTAssertTrue(updatesSource.contains("ChatPreparedMessageIdentityCache.shared.evict(objectID: previousTailIdentity.messageObjectID)"))
        XCTAssertTrue(updatesSource.contains("ChatPreparedMessageIdentityCache.shared.removeAll()"))

        // 运行时锁：驱逐旧尾消息与内存告警清空均立即生效。
        ChatPreparedMessageIdentityCache.shared.removeAll()
        let oldTail = UIMessage(
            id: KotlinUuid.companion.random(),
            role: .assistant,
            parts: [UIMessagePart.Text(text: "streaming snapshot 1", metadata: nil)],
            annotations: [],
            createdAt: IOSAgentToolEngine.nowLocalDateTime(),
            finishedAt: nil,
            modelId: nil,
            usage: nil,
            translation: nil
        )
        let newTail = UIMessage(
            id: oldTail.id,
            role: .assistant,
            parts: [UIMessagePart.Text(text: "streaming snapshot 2", metadata: nil)],
            annotations: [],
            createdAt: oldTail.createdAt,
            finishedAt: nil,
            modelId: nil,
            usage: nil,
            translation: nil
        )
        ChatPreparedMessageIdentityCache.shared.store(ChatMessageContentIdentity(oldTail, index: 0))
        XCTAssertEqual(ChatPreparedMessageIdentityCache.shared.countForTesting, 1)
        ChatPreparedMessageIdentityCache.shared.evict(oldTail)
        ChatPreparedMessageIdentityCache.shared.store(ChatMessageContentIdentity(newTail, index: 0))
        XCTAssertNil(ChatPreparedMessageIdentityCache.shared.existingIdentity(for: oldTail))
        XCTAssertNotNil(ChatPreparedMessageIdentityCache.shared.existingIdentity(for: newTail))
        XCTAssertEqual(ChatPreparedMessageIdentityCache.shared.countForTesting, 1)
        ChatPreparedMessageIdentityCache.shared.removeAll()
        XCTAssertEqual(ChatPreparedMessageIdentityCache.shared.countForTesting, 0)

        let tool = UIMessagePart.Tool(
            toolCallId: "hygiene-tool-1",
            toolName: "read_file",
            input: "{}",
            output: [UIMessagePart.Text(text: #"{"ok":true,"content":"sample"}"#, metadata: nil)],
            approvalState: ToolApprovalState.Auto.shared,
            streamIndex: nil,
            metadata: nil
        )
        _ = chatToolOutputAnalysisCache.analysis(for: tool)
        XCTAssertGreaterThan(chatToolOutputAnalysisCache.toolEntryCountForTesting, 0)
        chatToolOutputAnalysisCache.clearMemoryCache()
        XCTAssertEqual(chatToolOutputAnalysisCache.toolEntryCountForTesting, 0)

        let coordinator = try source("iosApp/Infrastructure/IOSMemoryPressureCoordinator.swift")
        XCTAssertTrue(coordinator.contains("ChatPreparedMessageIdentityCache.shared.removeAll()"))
        XCTAssertTrue(coordinator.contains("chatToolOutputAnalysisCache.clearMemoryCache()"))
    }
}
