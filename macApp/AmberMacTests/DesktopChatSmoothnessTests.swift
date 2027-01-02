import AppKit
import SwiftUI
import XCTest
@preconcurrency import Shared
@testable import AmberMac

/// Isolated benchmark + fracture regression + unified entrance tests for the macOS chat flow.
/// Uses temporary UserDefaults suites, temporary SQLite storage, and deterministic in-process transports
/// so real user data and configuration are never touched.
@MainActor final class DesktopChatSmoothnessTests: XCTestCase {
    private final class ControlledTransport: IOSAgentTextProvider, IOSAgentStreamingProvider, @unchecked Sendable {
        struct StepPlan: @unchecked Sendable {
            let ttftMs: Int
            let chunks: [String]
            let holdBeforeFinishMs: Int
            let reasoning: String?
            let toolCall: (id: String, name: String, args: String)?
            let failMessage: String?

            init(
                ttftMs: Int = 300,
                chunks: [String] = ["收到，已处理。"],
                holdBeforeFinishMs: Int = 0,
                reasoning: String? = nil,
                toolCall: (id: String, name: String, args: String)? = nil,
                failMessage: String? = nil
            ) {
                self.ttftMs = ttftMs
                self.chunks = chunks
                self.holdBeforeFinishMs = holdBeforeFinishMs
                self.reasoning = reasoning
                self.toolCall = toolCall
                self.failMessage = failMessage
            }
        }

        private let lock = NSLock()
        private var plans: [StepPlan]
        private(set) var requestCount = 0

        init(_ plans: [StepPlan]) {
            self.plans = plans
        }

        func generateText(providerSetting: ProviderSetting, messages: [UIMessage], params: TextGenerationParams) async throws -> MessageChunk {
            XCTFail("Expected streaming transport")
            throw CancellationError()
        }

        func streamText(
            providerSetting: ProviderSetting,
            messages: [UIMessage],
            params: TextGenerationParams,
            onChunk: @escaping @Sendable (MessageChunk) -> Void,
            onComplete: @escaping @Sendable () -> Void,
            onError: @escaping @Sendable (KotlinThrowable) -> Void
        ) -> Kotlinx_coroutines_coreJob? {
            let plan: StepPlan = lock.withLock {
                requestCount += 1
                if plans.isEmpty { return StepPlan(ttftMs: 50, chunks: ["默认回复"]) }
                return plans.removeFirst()
            }
            Task {
                do {
                    if plan.ttftMs > 0 {
                        try await Task.sleep(for: .milliseconds(plan.ttftMs))
                    }
                    try Task.checkCancellation()
                    if let fail = plan.failMessage {
                        onError(KotlinThrowable(message: fail))
                        return
                    }
                    let bridge = DesktopProviderBridge.shared
                    if let reasoning = plan.reasoning, !reasoning.isEmpty {
                        let msg = try bridge.messages(json: DesktopJSON.encode([
                            DesktopMessage(role: .assistant, text: "", reasoning: reasoning)
                        ]))[0]
                        onChunk(MessageChunk(id: "r-\(UUID().uuidString)", model: params.model.modelId, choices: [
                            UIMessageChoice(index: 0, delta: msg, message: nil, finishReason: nil)
                        ], usage: nil))
                    }
                    if let tool = plan.toolCall {
                        let msg = try bridge.toolInvocation(callId: tool.id, name: tool.name, arguments: tool.args)
                        onChunk(MessageChunk(id: "t-\(UUID().uuidString)", model: params.model.modelId, choices: [
                            UIMessageChoice(index: 0, delta: msg, message: nil, finishReason: "tool_calls")
                        ], usage: nil))
                        onComplete()
                        return
                    }
                    for (idx, chunkText) in plan.chunks.enumerated() {
                        try Task.checkCancellation()
                        let isLast = idx == plan.chunks.count - 1
                        let msg = try bridge.messages(json: DesktopJSON.encode([
                            DesktopMessage(role: .assistant, text: chunkText)
                        ]))[0]
                        let finish: String? = (isLast && plan.holdBeforeFinishMs == 0) ? "stop" : nil
                        onChunk(MessageChunk(id: "c-\(idx)", model: params.model.modelId, choices: [
                            UIMessageChoice(index: 0, delta: msg, message: nil, finishReason: finish)
                        ], usage: nil))
                        if !isLast {
                            try await Task.sleep(for: .milliseconds(25))
                        }
                    }
                    if plan.holdBeforeFinishMs > 0 {
                        try await Task.sleep(for: .milliseconds(plan.holdBeforeFinishMs))
                        try Task.checkCancellation()
                        let empty = try bridge.messages(json: DesktopJSON.encode([
                            DesktopMessage(role: .assistant, text: "")
                        ]))[0]
                        onChunk(MessageChunk(id: "c-end", model: params.model.modelId, choices: [
                            UIMessageChoice(index: 0, delta: empty, message: nil, finishReason: "stop")
                        ], usage: nil))
                    }
                    onComplete()
                } catch is CancellationError {
                    onError(KotlinThrowable(message: "cancelled"))
                } catch {
                    onError(KotlinThrowable(message: error.localizedDescription))
                }
            }
            return nil
        }
    }

    private func makeIsolatedWorkspace(
        messageCount: Int,
        memoryCount: Int,
        transport: ControlledTransport,
        toolsEnabled: Bool = true
    ) throws -> (workspace: DesktopWorkspace, root: URL, suite: String, storage: DesktopKMPConversationStorage, agentProvider: DesktopAgentProvider) {
        let root = URL.temporaryDirectory.appendingPathComponent("amber-smooth-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let suite = "amber.smooth.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let credentials = DesktopMemoryCredentials()
        let settings = DesktopSettings(defaults: defaults, credentials: credentials)
        settings.automaticallyFollowGeneration = true
        settings.replyDeliveryMode = .segmentedBlocks
        var config = DesktopProviderConfiguration(
            name: "Benchmark", kind: .openAI, baseURL: "http://127.0.0.1:1/v1", modelID: "gpt-5.4"
        )
        config.models[0].contextWindowTokens = 128_000
        try settings.saveProvider(config, apiKey: "bench-secret-key")
        settings.selectModel(config.models[0].id)

        let storage = DesktopKMPConversationStorage(directory: root.appendingPathComponent("conversations", isDirectory: true))
        let files = DesktopWorkspaceFiles(directory: root.appendingPathComponent("files", isDirectory: true))
        let knowledge = DesktopKnowledgeStore(directory: root.appendingPathComponent("knowledge", isDirectory: true))
        if memoryCount > 0 {
            for i in 0..<memoryCount {
                var record = DesktopMemoryRecord(
                    content: "用户偏好与历史记录条目 #\(i)：关于 macOS 对话流性能、界面动画流畅度、项目架构与日常安排的详细说明。",
                    scope: i < 15 ? .core : .longTerm,
                    kind: i < 20 ? .user : .note
                )
                record.confidence = 0.9
                record.pinned = i < 5
                _ = try knowledge.saveMemory(record)
            }
        }
        let tasks = DesktopAgentTasks(directory: root.appendingPathComponent("agent-runs", isDirectory: true), defaults: defaults)
        tasks.toolsEnabled = toolsEnabled
        tasks.subagentsEnabled = true
        tasks.autoApprove = true
        tasks.autoApproveHighRisk = true

        let textProvider = DesktopKMPProvider(settings: settings)
        let mcp = DesktopMCPManager(store: DesktopMCPStore(defaults: defaults, credentials: credentials))
        let collaborations = DesktopCollaborations(settings: settings, provider: textProvider)
        let searchSettings = DesktopSearchSettings(defaults: defaults, credentials: credentials)
        let agentProvider = DesktopAgentProvider(
            text: textProvider,
            tasks: tasks,
            files: files,
            knowledge: knowledge,
            mcp: mcp,
            collaborations: collaborations,
            searchSettings: searchSettings
        )
        agentProvider.testTransport = transport

        var messages: [DesktopMessage] = []
        messages.reserveCapacity(messageCount)
        let filler = String(repeating: "这是一段用于模拟真实长对话历史上下文与排版密度的测试文本。", count: 14)
        for i in 0..<messageCount {
            if i.isMultiple(of: 2) {
                messages.append(DesktopMessage(role: .user, text: "历史提问 #\(i)：\(filler.prefix(160))", createdAt: Date().addingTimeInterval(Double(-600 + i))))
            } else {
                messages.append(DesktopMessage(role: .assistant, text: "历史回复 #\(i)：\(filler)", createdAt: Date().addingTimeInterval(Double(-600 + i))))
            }
        }
        let conversation = DesktopConversation(title: "基准测试会话", messages: messages)
        let workspace = DesktopWorkspace(
            settings: settings,
            storage: storage,
            provider: agentProvider,
            initialConversations: [conversation],
            files: files,
            agentTasks: tasks,
            knowledge: knowledge,
            mcp: mcp,
            collaborations: collaborations,
            searchSettings: searchSettings
        )
        agentProvider.controlWorkspace = workspace
        return (workspace, root, suite, storage, agentProvider)
    }

    private func ms(_ duration: Duration) -> Double {
        let comps = duration.components
        return Double(comps.seconds) * 1_000.0 + Double(comps.attoseconds) / 1_000_000_000_000_000.0
    }

    private func saveProofSnapshot(host: NSView, name: String) throws {
        let envDir = ProcessInfo.processInfo.environment["AMBER_SAVE_PROOF_DIR"] ?? ""
        let sentinelDir = "/tmp/amber-smooth-proof"
        let dir: String
        if !envDir.isEmpty {
            dir = envDir
        } else if FileManager.default.fileExists(atPath: sentinelDir) {
            dir = sentinelDir
        } else {
            return
        }
        host.layoutSubtreeIfNeeded()
        let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        let url = URL(fileURLWithPath: dir, isDirectory: true).appendingPathComponent("\(name).png")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try png.write(to: url)
    }

    private func collectAccessibilityStrings(_ view: NSView) -> [String] {
        var values: [String] = []
        if let v = view.accessibilityValue() as? String, !v.isEmpty { values.append(v) }
        if let l = view.accessibilityLabel(), !l.isEmpty { values.append(l) }
        if let t = view.accessibilityTitle(), !t.isEmpty { values.append(t) }
        for child in view.subviews {
            values.append(contentsOf: collectAccessibilityStrings(child))
        }
        return values
    }

    func testPostFixStageLatenciesShortAndLongConversations() async throws {
        for (label, msgCount, memCount) in [("SHORT(2msg,0mem)", 2, 0), ("LONG(160msg,200mem)", 160, 200)] {
            let transport = ControlledTransport([
                .init(ttftMs: 250, chunks: ["你好，这是测试回复。"]),
                .init(ttftMs: 250, chunks: ["第二轮回复。"])
            ])
            let (workspace, root, suite, _, _) = try makeIsolatedWorkspace(
                messageCount: msgCount, memoryCount: memCount, transport: transport, toolsEnabled: true
            )
            defer {
                workspace.stopAll()
                UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
                try? FileManager.default.removeItem(at: root)
            }
            let owner = try XCTUnwrap(workspace.selectedID)
            workspace.persist(workspace.conversations[0])
            await workspace.persistence?.value

            let host = NSHostingView(rootView: VStack(spacing: 0) {
                DesktopSelectedTranscript(workspace: workspace, focusRequest: nil, findRequest: 0)
                DesktopComposer(workspace: workspace)
            }.frame(width: 820, height: 680).background(DesktopTheme.paper).environment(\.colorScheme, .light))
            let window = NSWindow(contentRect: .init(x: -20000, y: 0, width: 820, height: 680),
                                  styleMask: .borderless, backing: .buffered, defer: false)
            window.contentView = host
            window.orderFront(nil)
            defer { window.orderOut(nil); window.contentView = nil }
            try await Task.sleep(for: .milliseconds(250))
            host.layoutSubtreeIfNeeded()

            let tCfg0 = ContinuousClock.now
            let req = try workspace.requestConfiguration(submission: [], chatText: "测一下发送耗时")
            let tCfg = ms(ContinuousClock.now - tCfg0)

            let tUser0 = ContinuousClock.now
            _ = try workspace.provider.userMessage(id: UUID(), text: "测一下发送耗时", attachments: [])
            let tUser = ms(ContinuousClock.now - tUser0)

            let tReqMsg0 = ContinuousClock.now
            let reqMsgs = try workspace.requestMessages(
                workspace.conversations[0].messages,
                conversationID: owner,
                configuration: req.0,
                toolsEnabled: true,
                subagentsEnabled: true
            )
            let tReqMsg = ms(ContinuousClock.now - tReqMsg0)

            workspace.draft = "测一下回车上屏的真实延迟，看看卡在哪一段"
            let tSend0 = ContinuousClock.now
            _ = DesktopSendShortcut.returnKey.handleReturn(in: NSTextView(), modifiers: []) { workspace.send() }
            let tSendMain = ms(ContinuousClock.now - tSend0)
            host.layoutSubtreeIfNeeded()
            let tFirstLayout = ms(ContinuousClock.now - tSend0)

            let tPersist0 = ContinuousClock.now
            await workspace.persistence?.value
            let tPersist = ms(ContinuousClock.now - tPersist0)

            for _ in 0..<200 where (workspace.selectedConversation?.messages.last?.text.isEmpty ?? true) {
                try await Task.sleep(for: .milliseconds(10))
            }
            let tFirstChunk = ms(ContinuousClock.now - tSend0)

            print(String(format: "[BENCH-SEND][%@] requestConfig=%.2fms userMessage=%.2fms requestMessages=%.2fms(out=%d) | sendMain=%.2fms firstLayout=%.2fms persistWait=%.2fms firstToken=%.2fms",
                         label, tCfg, tUser, tReqMsg, reqMsgs.count, tSendMain, tFirstLayout, tPersist, tFirstChunk))
            XCTAssertTrue(workspace.draft.isEmpty)
            XCTAssertLessThan(tSendMain, 25.0, "[\(label)] sendMain should stay responsive without blocking MainActor")
        }
    }

    func testAppendDuringRunningToolHidesOrphanRowAndKeepsLiveStatus() async throws {
        let transport = ControlledTransport([
            .init(
                ttftMs: 40,
                chunks: [],
                reasoning: "先检查一下 synara hub 那边的状态",
                toolCall: (id: "call_tool_1", name: "terminal_exec", args: "{\"command\":\"sleep 0.35 && echo hub_checked\"}")
            ),
            .init(ttftMs: 360, chunks: ["已经看完反馈，手册扩展到 8000-10000 字的方案我也整理好了。"])
        ])
        let (workspace, root, suite, _, _) = try makeIsolatedWorkspace(
            messageCount: 2, memoryCount: 4, transport: transport, toolsEnabled: true
        )
        defer {
            workspace.stopAll()
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let owner = try XCTUnwrap(workspace.selectedID)
        workspace.settings.hidesToolCalls = true
        workspace.settings.thinkingDisplayMode = .hidden

        let host = NSHostingView(rootView: VStack(spacing: 0) {
            DesktopSelectedTranscript(workspace: workspace, focusRequest: nil, findRequest: 0)
            DesktopComposer(workspace: workspace)
        }.frame(width: 820, height: 680).background(DesktopTheme.paper).environment(\.colorScheme, .light))
        let window = NSWindow(contentRect: .init(x: -20000, y: 0, width: 820, height: 680),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = host
        window.orderFront(nil)
        defer { window.orderOut(nil); window.contentView = nil }
        try await Task.sleep(for: .milliseconds(200))

        // Send U1 which triggers reasoning + running tool_exec
        workspace.draft = "对了，synara hub 那边有反馈了，你去看看"
        workspace.send()

        var sawRunningTool = false
        for _ in 0..<150 {
            if let last = workspace.selectedConversation?.messages.last,
               last.tools.contains(where: { $0.status == .running }) {
                sawRunningTool = true
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(sawRunningTool, "应先进入真实工具执行中状态")

        // Append U2 while tool is actively executing
        workspace.draft = "对了，内置手册各端几乎都要超 4000 字了，可以扩展到 8000-10000 字"
        workspace.send()
        XCTAssertEqual(workspace.pendingFollowupBubbles(in: owner).count, 1)

        var sawPostDrainWait = false
        var snapshotCaptured = false
        for _ in 0..<300 {
            let msgs = workspace.selectedConversation?.messages ?? []
            let pending = workspace.pendingFollowupBubbles(in: owner)
            let projected = DesktopTranscriptTurnGrouping.projectRows(
                messages: msgs,
                hidesToolCalls: workspace.settings.hidesToolCalls,
                hidesThinking: workspace.settings.thinkingDisplayMode == .hidden
            )
            // Assert ZERO orphan completed assistant rows (reasoning/tools hidden, empty text) ever project
            for row in projected where row.element.role == .assistant && row.element.state == .complete {
                let hasVisibleText = !row.element.plainDisplayText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                let hasAttachments = !row.element.images.isEmpty
                    || !row.element.videos.isEmpty
                    || !row.element.audios.isEmpty
                XCTAssertTrue(hasVisibleText || hasAttachments, "隐藏思考与工具期间绝不能渲染出仅含 Agent 名字的空完成态行")
            }
            if workspace.isGenerating {
                let hasTrailingStreaming = projected.last?.element.role == .assistant
                    && projected.last?.element.state == .streaming
                    && pending.isEmpty
                let trailingInfo = workspace.liveTrailingStatusInfo(in: owner, hasPendingFollowups: !pending.isEmpty)
                XCTAssertTrue(hasTrailingStreaming || trailingInfo != nil,
                              "工具执行中与 drainSteer 后等待新模型首包期间必须持续有活跃单行状态")
                if pending.isEmpty, msgs.last?.role == .user,
                   msgs.last?.text.contains("8000-10000") == true {
                    sawPostDrainWait = true
                    if !snapshotCaptured {
                        try await Task.sleep(for: .milliseconds(120))
                        try saveProofSnapshot(host: host, name: "proof-tool-append-no-orphan-status-visible")
                        snapshotCaptured = true
                    }
                }
            } else if msgs.last?.text.contains("8000-10000 字的方案") == true {
                break
            }
            try await Task.sleep(for: .milliseconds(15))
        }
        XCTAssertTrue(sawPostDrainWait, "应经历工具结束 -> drainSteer 消费追加 -> 等待第二轮模型首包这一完整过渡窗口")
        try await Task.sleep(for: .milliseconds(320))
        try saveProofSnapshot(host: host, name: "proof-tool-append-complete")
        let finalMsgs = workspace.selectedConversation?.messages ?? []
        XCTAssertTrue(finalMsgs.last?.text.contains("8000-10000 字的方案") == true)
    }

    func testAppendSingleAndMultiSupplementsKeepContinuousStatusAndZeroOrphanRows() async throws {
        let transport = ControlledTransport([
            .init(ttftMs: 40, chunks: ["缓冲中未展示"], holdBeforeFinishMs: 4000),
            .init(ttftMs: 320, chunks: ["收到你的全部补充，这是合并后的答复。"])
        ])
        let (workspace, root, suite, _, _) = try makeIsolatedWorkspace(
            messageCount: 4, memoryCount: 10, transport: transport, toolsEnabled: true
        )
        defer {
            workspace.stopAll()
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let owner = try XCTUnwrap(workspace.selectedID)
        workspace.settings.hidesToolCalls = true
        workspace.settings.thinkingDisplayMode = .hidden

        let host = NSHostingView(rootView: VStack(spacing: 0) {
            DesktopSelectedTranscript(workspace: workspace, focusRequest: nil, findRequest: 0)
            DesktopComposer(workspace: workspace)
        }.frame(width: 820, height: 680).background(DesktopTheme.paper).environment(\.colorScheme, .light))
        let window = NSWindow(contentRect: .init(x: -20000, y: 0, width: 820, height: 680),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = host
        window.orderFront(nil)
        defer { window.orderOut(nil); window.contentView = nil }
        try await Task.sleep(for: .milliseconds(200))

        // Send initial message U1
        workspace.draft = "对了，去看看 synara hub 那边的反馈"
        workspace.send()
        for _ in 0..<150 where workspace.selectedConversation?.messages.last?.text != "缓冲中未展示" {
            try await Task.sleep(for: .milliseconds(10))
        }

        // Single append U2 + consecutive append U3
        let tAppend0 = ContinuousClock.now
        workspace.draft = "对了，内置手册扩展到 8000-10000 字"
        workspace.send()
        let tAppendMain = ms(ContinuousClock.now - tAppend0)
        // Immediately after append: liveTrailingStatusInfo must be available (0ms gap!)
        let trailingImmediate = workspace.liveTrailingStatusInfo(in: owner, hasPendingFollowups: true)
        XCTAssertNotNil(trailingImmediate, "追加消息后必须立刻有尾部单行状态，不得空白")

        workspace.draft = "顺便把移动端和桌面端差异也补齐"
        workspace.send()
        XCTAssertEqual(workspace.pendingFollowupBubbles(in: owner).count, 2)
        try await Task.sleep(for: .milliseconds(260))
        try saveProofSnapshot(host: host, name: "proof-after-append-status-visible")

        // Wait until drainSteer consumes both supplements into conversation.messages
        var tDrained: Double?
        var trailingAfterDrainPresent = false
        for _ in 0..<200 {
            let msgs = workspace.selectedConversation?.messages ?? []
            if msgs.last?.role == .user, msgs.last?.text == "顺便把移动端和桌面端差异也补齐" {
                tDrained = ms(ContinuousClock.now - tAppend0)
                let trailing = workspace.liveTrailingStatusInfo(in: owner, hasPendingFollowups: false)
                trailingAfterDrainPresent = trailing != nil
                XCTAssertEqual(trailing?.message.state, .streaming)
                XCTAssertFalse((trailing?.fallbackPhrase ?? "").isEmpty)
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNotNil(tDrained)
        XCTAssertTrue(trailingAfterDrainPresent, "drainSteer 消费追加后、新模型首包到达前必须持续保留尾部单行状态")
        print(String(format: "[BENCH-APPEND-POSTFIX] appendMain=%.2fms drainedAt=%.2fms statusGap=0.00ms",
                     tAppendMain, tDrained ?? -1))

        // Wait for final assistant completion
        for _ in 0..<200 where workspace.isGenerating {
            try await Task.sleep(for: .milliseconds(15))
        }
        try await Task.sleep(for: .milliseconds(320))
        try saveProofSnapshot(host: host, name: "proof-after-append-complete")
        XCTAssertTrue(workspace.selectedConversation?.messages.last?.text.contains("合并后的答复") == true)
    }

    func testHiddenReasoningAndHiddenToolsNeverProduceOrphanAgentNameRow() {
        let u1 = DesktopMessage(role: .user, text: "去看看 synara hub 反馈")
        let hiddenBoth = DesktopMessage(
            role: .assistant,
            text: "",
            reasoning: "模型内部思考过程（隐藏态不渲染）",
            state: .complete,
            tools: [DesktopToolCall(id: "t1", name: "search_web", input: "{}", output: "ok", status: .complete)]
        )
        let hiddenReasoningOnly = DesktopMessage(
            role: .assistant,
            text: "",
            reasoning: "纯推理但无文本（隐藏态不渲染）",
            state: .complete
        )
        let u2 = DesktopMessage(role: .user, text: "对了，内置手册扩展到 8000-10000 字")

        // When thinking is hidden AND tools are hidden, neither empty completed assistant row should render.
        let projectedHidden = DesktopTranscriptTurnGrouping.projectRows(
            messages: [u1, hiddenBoth, u2, hiddenReasoningOnly],
            hidesToolCalls: true,
            hidesThinking: true
        )
        XCTAssertEqual(projectedHidden.map(\.element.role), [.user, .user],
                       "隐藏思考与隐藏工具的空完成态助手行绝不能渲染成孤立的 Agent 名字行")

        // When thinking is visible (collapsed/expanded), the reasoning row IS renderable and kept.
        let projectedVisibleThinking = DesktopTranscriptTurnGrouping.projectRows(
            messages: [u1, hiddenBoth, u2],
            hidesToolCalls: true,
            hidesThinking: false
        )
        XCTAssertEqual(projectedVisibleThinking.map(\.element.role), [.user, .assistant, .user])

        // Streaming mode after completed tool with upfront reply text must keep a live status line (never .none).
        let placement = DesktopHumanStatusPhrase.resolvePlacement(
            isStreaming: true,
            isTaskStopping: false,
            hidesToolCalls: false,
            hasVisibleTools: true,
            hasAnyToolActivity: true,
            activeTools: [DesktopToolCall(id: "t1", name: "search_web", input: "{}", output: "ok", status: .complete)],
            personaPhrase: nil,
            hasReasoning: false,
            hasVisibleReplyText: true,
            isBufferingFirstSegment: false,
            isSegmented: false
        )
        XCTAssertNotEqual(placement, .none)
        XCTAssertNotEqual(placement, .toolBar)
    }

    func testAppendAfterFirstVisibleBubblePreservesDisplayedBubbleAndShowsStatus() async throws {
        let transport = ControlledTransport([
            .init(ttftMs: 25, chunks: ["第一段已经显示给用户看。<amber-split/>正在写第二段"], holdBeforeFinishMs: 450),
            .init(ttftMs: 60, chunks: ["接着回复你的第三点补充。"])
        ])
        let (workspace, root, suite, _, _) = try makeIsolatedWorkspace(
            messageCount: 2, memoryCount: 0, transport: transport, toolsEnabled: true
        )
        defer {
            workspace.stopAll()
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let owner = try XCTUnwrap(workspace.selectedID)

        workspace.draft = "帮我分两段写"
        workspace.send()
        for _ in 0..<150 {
            if let last = workspace.selectedConversation?.messages.last,
               !DesktopFinalBubbles.visible(last.text, streaming: true).isEmpty {
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(
            DesktopFinalBubbles.visible(workspace.selectedConversation?.messages.last?.text ?? "", streaming: true),
            ["第一段已经显示给用户看。"]
        )

        // Append U2 AFTER the first bubble is already visible on screen!
        workspace.draft = "对了顺便补充第三点"
        workspace.send()
        XCTAssertEqual(workspace.pendingFollowupBubbles(in: owner).map(\.text), ["对了顺便补充第三点"])
        XCTAssertNotNil(workspace.liveTrailingStatusInfo(in: owner, hasPendingFollowups: true))

        // Poll continuously while the first turn finishes and the second turn runs:
        // the already-displayed first bubble must NEVER disappear on ANY tick!
        for _ in 0..<250 {
            let stillHasFirst = (workspace.selectedConversation?.messages ?? []).contains {
                $0.role == .assistant && $0.text.contains("第一段已经显示给用户看。")
            }
            XCTAssertTrue(stillHasFirst, "已经显示的首个气泡在追加消息后绝不能突然消失")
            if !workspace.isGenerating && workspace.pendingFollowupBubbles(in: owner).isEmpty
                && (workspace.selectedConversation?.messages.last?.text.contains("第三点补充") == true) {
                break
            }
            try await Task.sleep(for: .milliseconds(15))
        }
        let texts = (workspace.selectedConversation?.messages ?? []).map(\.text)
        XCTAssertTrue(texts.contains(where: { $0.contains("第一段已经显示给用户看。") }))
        XCTAssertTrue(texts.contains(where: { $0.contains("对了顺便补充第三点") }))
        XCTAssertTrue(texts.contains(where: { $0.contains("第三点补充") }))
    }

    func testAppendDuringToolRunStopAndFailureShowExplicitTerminalStates() async throws {
        // 1. Stop after append while waiting on slow model after drain
        do {
            let transport = ControlledTransport([
                .init(ttftMs: 30, chunks: ["缓冲中"], holdBeforeFinishMs: 4000),
                .init(ttftMs: 4000, chunks: ["不会到达"])
            ])
            let (workspace, root, suite, _, _) = try makeIsolatedWorkspace(
                messageCount: 2, memoryCount: 0, transport: transport, toolsEnabled: true
            )
            defer {
                workspace.stopAll()
                UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
                try? FileManager.default.removeItem(at: root)
            }
            let owner = try XCTUnwrap(workspace.selectedID)
            workspace.draft = "开始任务"
            workspace.send()
            for _ in 0..<150 where workspace.selectedConversation?.messages.last?.text != "缓冲中" {
                try await Task.sleep(for: .milliseconds(10))
            }
            workspace.draft = "补充一条后准备停止"
            workspace.send()
            for _ in 0..<150 where workspace.selectedConversation?.messages.last?.text != "补充一条后准备停止" {
                try await Task.sleep(for: .milliseconds(10))
            }
            workspace.stop()
            for _ in 0..<150 where workspace.isGenerating {
                try await Task.sleep(for: .milliseconds(10))
            }
            let last = try XCTUnwrap(workspace.selectedConversation?.messages.last)
            XCTAssertEqual(last.role, .assistant)
            XCTAssertEqual(last.state, .cancelled, "追加后停止必须落出明确的已停止终态助手消息，不得默默消失或卡住状态行")
            XCTAssertNil(workspace.liveTrailingStatusInfo(in: owner, hasPendingFollowups: false))
        }

        // 2. Provider failure after append shows explicit failed terminal state
        do {
            let transport = ControlledTransport([
                .init(ttftMs: 30, chunks: ["缓冲中"], holdBeforeFinishMs: 4000),
                .init(ttftMs: 40, failMessage: "upstream 502 error")
            ])
            let (workspace, root, suite, _, _) = try makeIsolatedWorkspace(
                messageCount: 2, memoryCount: 0, transport: transport, toolsEnabled: true
            )
            defer {
                workspace.stopAll()
                UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
                try? FileManager.default.removeItem(at: root)
            }
            let owner = try XCTUnwrap(workspace.selectedID)
            workspace.draft = "开始任务"
            workspace.send()
            for _ in 0..<150 where workspace.selectedConversation?.messages.last?.text != "缓冲中" {
                try await Task.sleep(for: .milliseconds(10))
            }
            workspace.draft = "补充一条后遇到报错"
            workspace.send()
            for _ in 0..<200 where workspace.isGenerating {
                try await Task.sleep(for: .milliseconds(10))
            }
            let last = try XCTUnwrap(workspace.selectedConversation?.messages.last)
            XCTAssertEqual(last.role, .assistant)
            XCTAssertEqual(last.state, .failed, "追加后报错必须落出明确的失败终态助手消息")
            XCTAssertNil(workspace.liveTrailingStatusInfo(in: owner, hasPendingFollowups: false))
        }
    }

    func testUnifiedEntranceCoversAllPartsRespectsReduceMotionAndInheritsHandoff() throws {
        let allParts: [DesktopBubbleArrivals.Part] = [
            .row, .timestamp, .header, .replyQuote, .reasoning, .toolBar,
            .status, .terminalNotice, .topicDivider, .retryAction,
            .text(0, 0), .media(0)
        ]
        for part in allParts {
            XCTAssertEqual(
                DesktopBubbleEntrance.initialOffset(for: part, reduceMotion: false),
                DesktopBubbleEntrance.Style.offsetY,
                "All newly appearing elements must share the same upward offset (\(part))"
            )
            XCTAssertEqual(
                DesktopBubbleEntrance.initialOffset(for: part, reduceMotion: true),
                0,
                "Reduce Motion must disable upward displacement (\(part))"
            )
        }

        // Handoff from synthetic trailing status row to real assistant row must inherit .header + .status
        // so the agent name and status line never replay entrance, while new reply text DOES animate.
        let arrivals = DesktopBubbleArrivals()
        let owner = UUID()
        let trailingID = UUID()
        let realReplyID = UUID()
        arrivals.insert(.local(owner, trailingID))
        let trailingTicket = try XCTUnwrap(arrivals[.local(owner, trailingID)])
        XCTAssertTrue(trailingTicket.claim(.header))
        XCTAssertTrue(trailingTicket.claim(.status))

        arrivals.insert(.local(owner, realReplyID))
        let realTicket = try XCTUnwrap(arrivals[.local(owner, realReplyID)])
        realTicket.inheritShown([.header, .status], from: trailingTicket)
        XCTAssertFalse(realTicket.pending(.header))
        XCTAssertFalse(realTicket.pending(.status))
        XCTAssertTrue(realTicket.pending(.text(0, 0)))
        XCTAssertTrue(realTicket.claim(.text(0, 0)))
        XCTAssertFalse(realTicket.claim(.text(0, 0)), "Claimed parts must never replay on view reuse")

        // Topic divider has its own slot so clicking New Topic animates only the divider, not the message above.
        let dividerTarget = UUID()
        arrivals.insert(.topicDivider(owner, dividerTarget))
        let dividerTicket = try XCTUnwrap(arrivals[.topicDivider(owner, dividerTarget)])
        XCTAssertTrue(dividerTicket.claim(.topicDivider))
        XCTAssertFalse(dividerTicket.claim(.topicDivider))
        XCTAssertNil(arrivals[.local(owner, dividerTarget)])
    }
}
