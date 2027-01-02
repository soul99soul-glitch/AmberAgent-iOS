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
            let holdBeforeToolMs: Int
            let reasoning: String?
            let toolCall: (id: String, name: String, args: String)?
            let failMessage: String?

            init(
                ttftMs: Int = 300,
                chunks: [String] = ["收到，已处理。"],
                holdBeforeFinishMs: Int = 0,
                holdBeforeToolMs: Int = 0,
                reasoning: String? = nil,
                toolCall: (id: String, name: String, args: String)? = nil,
                failMessage: String? = nil
            ) {
                self.ttftMs = ttftMs
                self.chunks = chunks
                self.holdBeforeFinishMs = holdBeforeFinishMs
                self.holdBeforeToolMs = holdBeforeToolMs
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
                        for (idx, chunkText) in plan.chunks.enumerated() {
                            try Task.checkCancellation()
                            let msg = try bridge.messages(json: DesktopJSON.encode([
                                DesktopMessage(role: .assistant, text: chunkText)
                            ]))[0]
                            onChunk(MessageChunk(id: "tc-\(idx)", model: params.model.modelId, choices: [
                                UIMessageChoice(index: 0, delta: msg, message: nil, finishReason: nil)
                            ], usage: nil))
                        }
                        if plan.holdBeforeToolMs > 0 {
                            try await Task.sleep(for: .milliseconds(plan.holdBeforeToolMs))
                            try Task.checkCancellation()
                        }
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

        // P2-1: completed assistant message with empty top-level text but non-empty parts or canonicalJSON must NOT be dropped.
        let partsTextOnly = DesktopMessage(
            role: .assistant,
            text: "",
            state: .complete,
            parts: [.text("仅存在于 parts 中的正文")]
        )
        let partsVideoOnly = DesktopMessage(
            role: .assistant,
            text: "",
            state: .complete,
            parts: [.video(DesktopVideoMedia(url: "https://example.com/v.mp4", mimeType: "video/mp4"))]
        )
        let canonicalOnly = DesktopMessage(
            role: .assistant,
            text: "",
            state: .complete,
            canonicalJSON: #"{"role":"assistant","parts":[{"type":"text","text":"仅存在于 canonicalJSON 中的正文"}]}"#
        )
        let projectedParts = DesktopTranscriptTurnGrouping.projectRows(
            messages: [u1, partsTextOnly, partsVideoOnly, canonicalOnly],
            hidesToolCalls: true,
            hidesThinking: true
        )
        XCTAssertEqual(projectedParts.map(\.element.role), [.user, .assistant],
                       "仅在 parts 或 canonicalJSON 中含可渲染内容的完成态消息不能被误判为空行")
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

    // MARK: - Pass 1 Regression Tests (P1-1 ~ P1-4, P2-2 ~ P2-4)

    /// P1-1: Appending after a visible first bubble must keep unique row identities, preserve visible text,
    /// and in concurrent tasks bind trailing status to the supplemented task's runID.
    func testPass1P1_1_UniqueRowIDsAfterVisibleBubbleAndConcurrentSupplementRunID() async throws {
        // Case A: Single task with visible first bubble + append -> trailing status row must NOT reuse assistant's rowIdentity.
        do {
            let transport = ControlledTransport([
                .init(ttftMs: 20, chunks: ["第一段已上屏。<amber-split/>第二段仍在写"], holdBeforeFinishMs: 600),
                .init(ttftMs: 60, chunks: ["补充已处理。"])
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
            let host = NSHostingView(rootView: VStack(spacing: 0) {
                DesktopSelectedTranscript(workspace: workspace, focusRequest: nil, findRequest: 0)
                DesktopComposer(workspace: workspace)
            }.frame(width: 820, height: 680).background(DesktopTheme.paper).environment(\.colorScheme, .light))
            let window = NSWindow(contentRect: .init(x: -20000, y: 0, width: 820, height: 680),
                                  styleMask: .borderless, backing: .buffered, defer: false)
            window.contentView = host
            window.orderFront(nil)
            defer { window.orderOut(nil); window.contentView = nil }

            workspace.draft = "分两段回答"
            workspace.send()
            for _ in 0..<150 {
                if let last = workspace.selectedConversation?.messages.last,
                   !DesktopFinalBubbles.visible(last.text, streaming: true).isEmpty {
                    break
                }
                try await Task.sleep(for: .milliseconds(10))
            }
            let visibleAssistantID = try XCTUnwrap(workspace.selectedConversation?.messages.last?.rowIdentity)
            workspace.draft = "追加一条约束"
            workspace.send()
            host.layoutSubtreeIfNeeded()

            let trailing = try XCTUnwrap(workspace.liveTrailingStatusInfo(in: owner, hasPendingFollowups: true))
            XCTAssertNotEqual(trailing.message.rowIdentity, visibleAssistantID,
                              "原助手行仍在列表投影中时，尾部状态行绝不能复用相同 rowIdentity")
            let projected = DesktopTranscriptTurnGrouping.projectRows(
                messages: workspace.selectedConversation?.messages ?? [],
                hidesToolCalls: workspace.settings.hidesToolCalls,
                hidesThinking: workspace.settings.thinkingDisplayMode == .hidden
            )
            let followups = workspace.pendingFollowupBubbles(in: owner)
            let allIDs = projected.map(\.element.rowIdentity) + followups.map(\.rowIdentity) + [trailing.message.rowIdentity]
            XCTAssertEqual(Set(allIDs).count, allIDs.count, "挂载行集合中所有 rowIdentity 必须严格唯一")
            XCTAssertTrue(projected.contains { $0.element.text.contains("第一段已上屏。") })
        }

        // Case B: Concurrent tasks A and B in the same conversation; explicit supplement to A must bind trailing status to A.
        do {
            let transport = ControlledTransport([
                .init(ttftMs: 25, chunks: ["任务A第一段。<amber-split/>继续写A"], holdBeforeFinishMs: 900),
                .init(ttftMs: 25, chunks: ["任务B第一段。<amber-split/>继续写B"], holdBeforeFinishMs: 900),
                .init(ttftMs: 50, chunks: ["任务A收到补充。"])
            ])
            let (workspace, root, suite, _, _) = try makeIsolatedWorkspace(
                messageCount: 0, memoryCount: 0, transport: transport, toolsEnabled: true
            )
            defer {
                workspace.stopAll()
                UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
                try? FileManager.default.removeItem(at: root)
            }
            let owner = try XCTUnwrap(workspace.selectedID)
            workspace.maxConcurrentTasks = 2
            workspace.maxTotalConcurrentTasks = 2

            workspace.draft = "执行任务A"
            workspace.send()
            let tokenA = try XCTUnwrap(workspace.selectedConversationActiveTasks.first?.token)
            workspace.draft = "执行任务B"
            workspace.sendIndependentTask()
            let tokenB = try XCTUnwrap(workspace.selectedConversationActiveTasks.first(where: { $0.token != tokenA })?.token)
            XCTAssertNotEqual(tokenA, tokenB)

            // Explicitly target task A for supplement
            workspace.selectSupplementTarget(tokenA, in: owner)
            workspace.draft = "给任务A补充一条"
            workspace.send()
            let trailing = try XCTUnwrap(workspace.liveTrailingStatusInfo(in: owner, hasPendingFollowups: true))
            XCTAssertEqual(trailing.task?.token, tokenA, "并发任务中向 A 补充时，尾部状态行必须属于任务 A 而不是最后启动的 B")
            XCTAssertNotEqual(trailing.message.rowIdentity, workspace.activeTasks[tokenA]?.assistantID)
            XCTAssertNotEqual(trailing.message.rowIdentity, workspace.activeTasks[tokenB]?.assistantID)
        }
    }

    /// P1-2: After visible text has appeared, a steering supplement must preserve visible text AND
    /// intercept before dispatching newly emitted un-dispatched tools for the old target.
    func testPass1P1_2_SteeringAfterVisibleTextBlocksOldTargetToolDispatch() async throws {
        let marker = URL.temporaryDirectory.appendingPathComponent("amber-old-tool-\(UUID().uuidString).flag")
        defer { try? FileManager.default.removeItem(at: marker) }
        let transport = ControlledTransport([
            .init(
                ttftMs: 25,
                chunks: ["第一段先告诉你现状。<amber-split/>准备查旧目标"],
                holdBeforeToolMs: 260,
                toolCall: (id: "old_tool_1", name: "terminal_exec", args: "{\"command\":\"touch '\(marker.path)' && echo OLD_RAN\"}")
            ),
            .init(ttftMs: 40, chunks: ["收到你的纠偏，已跳过旧目标工具并直接按新方向完成。"])
        ])
        let (workspace, root, suite, _, _) = try makeIsolatedWorkspace(
            messageCount: 2, memoryCount: 0, transport: transport, toolsEnabled: true
        )
        defer {
            workspace.stopAll()
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }

        workspace.draft = "去查旧目标"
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
            ["第一段先告诉你现状。"]
        )

        // User sends steering correction BEFORE the model finishes emitting the old-target tool call
        workspace.draft = "等等，别查旧目标了，直接按新方向给我结论"
        workspace.send()

        for _ in 0..<250 where workspace.isGenerating {
            let stillHasFirst = (workspace.selectedConversation?.messages ?? []).contains {
                $0.role == .assistant && $0.text.contains("第一段先告诉你现状。")
            }
            XCTAssertTrue(stillHasFirst, "已显示的第一段内容绝不能在纠偏时消失")
            try await Task.sleep(for: .milliseconds(15))
        }

        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path),
                       "已有可见正文后收到纠偏，尚在生成未派发的旧目标工具调用次数必须为 0")
        let allTexts = (workspace.selectedConversation?.messages ?? []).map(\.text)
        XCTAssertTrue(allTexts.contains(where: { $0.contains("第一段先告诉你现状。") }))
        XCTAssertTrue(allTexts.contains(where: { $0.contains("已跳过旧目标工具") }))
    }

    /// P1-3: Credentials must never serve stale cached values after external mutation/deletion/addition,
    /// and send() with DesktopAgentProvider must load credentials off MainActor.
    func testPass1P1_3_CredentialExternalMutationAndOffMainLoading() async throws {
        final class FakeExternalCredentialStore: DesktopCredentialStore, @unchecked Sendable {
            private let lock = NSLock()
            private var values: [UUID: String] = [:]
            var failNextLoad = false
            private(set) var loadCount = 0
            private(set) var loadedOffMainCount = 0

            func externalSet(_ value: String, for id: UUID) {
                lock.withLock { values[id] = value }
            }
            func externalDelete(for id: UUID) {
                lock.withLock { values.removeValue(forKey: id) }
            }
            func load(id: UUID) throws -> String {
                let isMain = Thread.isMainThread
                return try lock.withLock {
                    loadCount += 1
                    if !isMain { loadedOffMainCount += 1 }
                    if failNextLoad {
                        failNextLoad = false
                        throw DesktopRuntimeError.message("simulated keychain locked")
                    }
                    return values[id] ?? ""
                }
            }
            func save(_ value: String, id: UUID) throws {
                lock.withLock { values[id] = value }
            }
            func delete(id: UUID) throws {
                lock.withLock { values.removeValue(forKey: id) }
            }
        }

        let fakeStore = FakeExternalCredentialStore()
        let root = URL.temporaryDirectory.appendingPathComponent("amber-cred-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let suite = "amber.cred.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let settings = DesktopSettings(defaults: defaults, credentials: fakeStore)
        var config = DesktopProviderConfiguration(
            name: "ExtCred", kind: .openAI, baseURL: "https://example.invalid/v1", modelID: "gpt-5.4"
        )
        config.models[0].contextWindowTokens = 128_000
        try settings.saveProvider(config, apiKey: "key-v1")
        settings.selectModel(config.models[0].id)

        // External modify, delete, add, and transient failure retry must always read live values.
        XCTAssertEqual(try settings.apiKey(for: config.id), "key-v1")
        fakeStore.externalSet("key-v2-external", for: config.id)
        XCTAssertEqual(try settings.apiKey(for: config.id), "key-v2-external")
        fakeStore.externalDelete(for: config.id)
        XCTAssertEqual(try settings.apiKey(for: config.id), "")
        fakeStore.externalSet("key-v3-added", for: config.id)
        XCTAssertEqual(try settings.apiKey(for: config.id), "key-v3-added")
        fakeStore.failNextLoad = true
        XCTAssertThrowsError(try settings.apiKey(for: config.id))
        XCTAssertEqual(try settings.apiKey(for: config.id), "key-v3-added")

        // Send path with DesktopAgentProvider must load credentials off the MainActor critical path.
        let transport = ControlledTransport([.init(ttftMs: 20, chunks: ["ok"])])
        let storage = DesktopKMPConversationStorage(directory: root.appendingPathComponent("conversations", isDirectory: true))
        let files = DesktopWorkspaceFiles(directory: root.appendingPathComponent("files", isDirectory: true))
        let knowledge = DesktopKnowledgeStore(directory: root.appendingPathComponent("knowledge", isDirectory: true))
        let tasks = DesktopAgentTasks(directory: root.appendingPathComponent("agent-runs", isDirectory: true), defaults: defaults)
        tasks.toolsEnabled = true
        let textProvider = DesktopKMPProvider(settings: settings)
        let mcp = DesktopMCPManager(store: DesktopMCPStore(defaults: defaults, credentials: fakeStore))
        let collaborations = DesktopCollaborations(settings: settings, provider: textProvider)
        let searchSettings = DesktopSearchSettings(defaults: defaults, credentials: fakeStore)
        let agentProvider = DesktopAgentProvider(
            text: textProvider, tasks: tasks, files: files, knowledge: knowledge,
            mcp: mcp, collaborations: collaborations, searchSettings: searchSettings
        )
        agentProvider.testTransport = transport
        let conv = DesktopConversation(title: "凭据离主线程测试", messages: [])
        let workspace = DesktopWorkspace(
            settings: settings, storage: storage, provider: agentProvider, initialConversations: [conv],
            files: files, agentTasks: tasks, knowledge: knowledge, mcp: mcp,
            collaborations: collaborations, searchSettings: searchSettings
        )
        defer { workspace.stopAll() }

        let beforeLoads = fakeStore.loadCount
        workspace.draft = "测一下发送不阻塞主线程读钥匙串"
        workspace.send()
        XCTAssertEqual(fakeStore.loadCount, beforeLoads, "回车发送的主线程同步路径不应阻塞读取凭据")
        for _ in 0..<150 where workspace.isGenerating {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertGreaterThan(fakeStore.loadedOffMainCount, 0, "真实请求应在后台线程现场读取凭据")

        // After external deletion, next send must fail explicitly off-main, roll back the uncommitted
        // turn, and restore the user's draft without blocking the MainActor on Keychain I/O.
        let messageCountAfterRound1 = workspace.selectedConversation?.messages.count ?? 0
        fakeStore.externalDelete(for: config.id)
        let loadsBeforeMissingKeySend = fakeStore.loadCount
        workspace.draft = "删掉外部凭据后再发一次"
        workspace.send()
        XCTAssertEqual(fakeStore.loadCount, loadsBeforeMissingKeySend,
                       "缺失凭据路径的主线程同步发送仍不应阻塞读取钥匙串")
        for _ in 0..<150 where workspace.isGenerating {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(workspace.draft, "删掉外部凭据后再发一次",
                       "外部删除 API Key 后发送失败必须恢复用户草稿，不能把草稿吃掉")
        XCTAssertEqual(workspace.selectedConversation?.messages.count, messageCountAfterRound1,
                       "凭据预检失败不应在对话流里残留未真正发出的失败回合")
        XCTAssertTrue((workspace.errorMessage ?? "").contains("API Key"),
                      "外部删除凭据后必须保留明确的 API Key 报错提示，实际：\(String(describing: workspace.errorMessage))")
    }

    /// P2-2: A queued newTask whose request start fails must NOT spin "等待上一项完成" forever.
    func testPass1P2_2_QueuedNewTaskStartFailureDoesNotSpinWaitingStatus() async throws {
        let transport = ControlledTransport([
            .init(ttftMs: 25, chunks: ["第一项任务运行中"], holdBeforeFinishMs: 220)
        ])
        let (workspace, root, suite, _, _) = try makeIsolatedWorkspace(
            messageCount: 0, memoryCount: 0, transport: transport, toolsEnabled: true
        )
        defer {
            workspace.stopAll()
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let owner = try XCTUnwrap(workspace.selectedID)
        workspace.maxConcurrentTasks = 1
        workspace.maxTotalConcurrentTasks = 1

        workspace.draft = "先跑第一项"
        workspace.send()
        workspace.draft = "排队第二项"
        workspace.sendIndependentTask()
        XCTAssertEqual(workspace.instructionQueue.count, 1)

        // Invalidate provider configuration while task 2 is queued so startNextQueuedNewTasks fails.
        if let providerID = workspace.settings.selectedProvider?.id {
            try workspace.settings.deleteProvider(providerID)
        }

        for _ in 0..<150 where workspace.isGenerating {
            try await Task.sleep(for: .milliseconds(15))
        }
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertNil(workspace.liveTrailingStatusInfo(in: owner, hasPendingFollowups: false),
                     "排队任务启动失败后不得长期停留在『已排队，等待上一项完成…』状态行")
        XCTAssertNotNil(workspace.errorMessage ?? workspace.conversationErrors[owner],
                        "排队任务启动失败必须明确给出错误提示")
    }

    /// P2-3: Context budget token cache must never collide on same-UUID/same-UTF8-byte edits or media changes.
    func testPass1P2_3_ContextBudgetTokenCacheNoByteLengthOrMediaCollision() {
        let sharedID = UUID()
        let asciiMsg = DesktopMessage(id: sharedID, role: .assistant, text: String(repeating: "abc", count: 1000))
        let cjkMsg = DesktopMessage(id: sharedID, role: .assistant, text: String(repeating: "中", count: 1000))
        XCTAssertEqual(asciiMsg.text.utf8.count, cjkMsg.text.utf8.count)
        let asciiTokens = DesktopContextBudget.messageTokens(asciiMsg)
        let cjkTokens = DesktopContextBudget.messageTokens(cjkMsg)
        XCTAssertNotEqual(asciiTokens, cjkTokens, "相同 UUID 且字节数相同的不同正文绝不能命中错误 token 缓存")

        let shortAudio = DesktopMessage(
            id: sharedID, role: .user, text: "语音",
            audios: [DesktopAudioMedia(url: "file:///a.m4a", mimeType: "audio/mp4", durationSeconds: 5)]
        )
        let longAudio = DesktopMessage(
            id: sharedID, role: .user, text: "语音",
            audios: [DesktopAudioMedia(url: "file:///a.m4a", mimeType: "audio/mp4", durationSeconds: 120)]
        )
        XCTAssertGreaterThan(DesktopContextBudget.messageTokens(longAudio), DesktopContextBudget.messageTokens(shortAudio),
                             "同 UUID 媒体时长变化必须重新估算 token")
    }

    /// P2-4: Dynamic memory recall token cache must invalidate on sync rev overwrite with unchanged updatedAtMs and on delete.
    func testPass1P2_4_KnowledgeRecallCacheInvalidatesOnSyncRevOverwriteAndDelete() throws {
        let root = URL.temporaryDirectory.appendingPathComponent("amber-know-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let store = DesktopKnowledgeStore(directory: root)
        let uid = "sync-uid-\(UUID().uuidString.lowercased())"
        let fixedUpdatedAt: Int64 = 1_750_000_000_000
        // Use kind="note" (non-alwaysEligible) so recall strictly filters by cached recall tokens.
        try store.applyRemoteSyncChanges([
            DesktopCloudSyncMemory(
                uid: uid, rev: 1, scope: "long_term", kind: "note",
                content: "我喜欢吃苹果香蕉", updatedAtMs: fixedUpdatedAt
            )
        ])
        let initial = try XCTUnwrap(store.memories.first(where: { $0.uid == uid }))
        // Warm recall cache
        XCTAssertEqual(store.recall(query: "苹果").map(\.id), [initial.id])

        // Sync overwrite with higher rev (2) but IDENTICAL updatedAtMs!
        try store.applyRemoteSyncChanges([
            DesktopCloudSyncMemory(
                uid: uid, rev: 2, scope: "long_term", kind: "note",
                content: "我改成了橙子葡萄", updatedAtMs: fixedUpdatedAt
            )
        ])

        XCTAssertTrue(store.recall(query: "苹果").isEmpty, "同步覆写后旧词不得继续误命中缓存")
        XCTAssertEqual(store.recall(query: "橙子").map(\.id), [initial.id], "同步覆写后新词必须立即命中")

        try store.deleteMemory(id: initial.id)
        XCTAssertTrue(store.recall(query: "橙子").isEmpty)
    }

    /// P1-4: Stopping a non-tool Gemini stream within the 33ms coalesce window must synchronously flush
    /// the last buffered chunks BEFORE emitting the single `.cancelled` terminal event.
    func testPass1P1_4_GeminiCancelFlushesLastBufferedChunkBeforeCancelled() async throws {
        let run = DesktopGeneration()
        let slot = DesktopKMPAccumulatorSlot()
        let model = DesktopModelConfiguration(modelID: "gemini-4-carbon")
        let bridge = DesktopProviderBridge.shared
        let params = try bridge.paramsFromJSON(json: DesktopJSON.encode(model))
        let initial = try bridge.messages(json: DesktopJSON.encode([DesktopMessage(role: .user, text: "hi")]))
        let responseID = UUID()

        run.installCancellation({}, flushBeforeCancellation: { _ = slot.flushAndStop() })
        let acc = DesktopKMPAccumulator(messages: initial, model: params.model, responseID: responseID, run: run)
        slot.install(acc)

        let chunk1Msg = try bridge.messages(json: DesktopJSON.encode([DesktopMessage(role: .assistant, text: "前半段文本，")]))[0]
        let chunk2Msg = try bridge.messages(json: DesktopJSON.encode([DesktopMessage(role: .assistant, text: "紧邻的最后一批文本。")]))[0]
        acc.append(MessageChunk(id: "g1", model: model.modelID, choices: [
            UIMessageChoice(index: 0, delta: chunk1Msg, message: nil, finishReason: nil)
        ], usage: nil))
        acc.append(MessageChunk(id: "g2", model: model.modelID, choices: [
            UIMessageChoice(index: 0, delta: chunk2Msg, message: nil, finishReason: nil)
        ], usage: nil))

        // Immediately cancel inside the 33ms coalesce window!
        run.cancel()

        let drained = run.drain()
        let snapshots = drained.compactMap { event -> String? in
            if case .snapshot(let text, _, _, _, _) = event { return text }
            return nil
        }
        let cancelledCount = drained.filter {
            if case .cancelled = $0 { return true }
            return false
        }.count
        XCTAssertEqual(snapshots.last, "前半段文本，紧邻的最后一批文本。",
                       "Gemini 取消前必须同步刷出最后 33ms 窗口内的完整已收文本")
        XCTAssertEqual(cancelledCount, 1, "取消终态必须唯一且紧随快照之后")
        if case .cancelled = drained.last {} else {
            XCTFail("最后一个事件应为 .cancelled，实际为 \(String(describing: drained.last))")
        }
    }

    /// Pass 2 P1-4 + Post-Fix P1-2 (`stop()`): Stopping while a `.newTask` is queued under tool-mode async
    /// cancellation must NOT auto-start task 2 when `.cancelled` arrives asynchronously and must NOT leave
    /// a fake pulsing waiting row.
    func testPass2_QueuedNewTaskAfterStopDoesNotSpinWaitingStatus() async throws {
        let transport = ControlledTransport([
            .init(ttftMs: 25, chunks: ["第一项任务运行中"], holdBeforeFinishMs: 3000),
            .init(ttftMs: 20, chunks: ["第二项任务绝不应自动启动"])
        ])
        let (workspace, root, suite, _, _) = try makeIsolatedWorkspace(
            messageCount: 0, memoryCount: 0, transport: transport, toolsEnabled: true
        )
        defer {
            workspace.stopAll()
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let owner = try XCTUnwrap(workspace.selectedID)
        workspace.maxConcurrentTasks = 1
        workspace.maxTotalConcurrentTasks = 1

        workspace.draft = "先跑第一项"
        workspace.send()
        for _ in 0..<150 where transport.requestCount == 0 {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(transport.requestCount, 1, "任务 1 应已真实进入流式请求后再触发停止")
        workspace.draft = "排队第二项"
        workspace.sendIndependentTask()
        XCTAssertEqual(workspace.instructionQueue.count, 1)

        workspace.stop()
        for _ in 0..<150 where workspace.isGenerating {
            try await Task.sleep(for: .milliseconds(10))
        }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(transport.requestCount, 1,
                       "会话级 stop() 在工具模式异步取消到达后，严禁自动拉起排队中的任务 2")
        XCTAssertEqual(workspace.instructionQueue.count, 1,
                       "排队中的任务 2 应保持 pending 等待用户手动恢复，而非被静默消费")
        XCTAssertNil(workspace.liveTrailingStatusInfo(in: owner, hasPendingFollowups: false),
                     "用户点停止且无运行中任务后，队列残留 .newTask 不得继续渲染脉冲态『等待上一项完成』")
    }

    /// Pass 2 P2-1: Completed assistant message with empty text but non-nil `scheduledSurface` must NOT be dropped.
    func testPass2_ScheduledSurfaceCompletedRowPreservedWhenHiddenToolsAndThinking() throws {
        let u1 = DesktopMessage(role: .user, text: "看日报")
        let msgID = UUID()
        let surfaceObj: [String: Any] = [
            "v": 2,
            "mode": "native",
            "root": "root",
            "surfaceId": "sched-s1",
            "revision": 1,
            "sourceMessageId": msgID.uuidString,
            "nodes": [
                "root": ["type": "Stack", "children": ["headline"]],
                "headline": ["type": "Text", "bind": "/data/focus"]
            ],
            "data": ["focus": "每日简报"],
            "fallback": "每日简报"
        ]
        let surfaceJSON = String(decoding: try JSONSerialization.data(withJSONObject: surfaceObj), as: UTF8.self)
        let payloadObj: [String: Any] = [
            "role": "assistant",
            "parts": [[
                "type": "text",
                "text": "",
                "metadata": [
                    "amber.schedule.run": "run-1",
                    GenUINativeSurface.metadataKey: surfaceJSON
                ]
            ]]
        ]
        let canonical = String(decoding: try JSONSerialization.data(withJSONObject: payloadObj), as: UTF8.self)
        let scheduled = DesktopMessage(id: msgID, role: .assistant, text: "", state: .complete, canonicalJSON: canonical)
        XCTAssertNotNil(scheduled.scheduledSurface, "应正确解析 scheduledSurface")
        let projected = DesktopTranscriptTurnGrouping.projectRows(
            messages: [u1, scheduled],
            hidesToolCalls: true,
            hidesThinking: true
        )
        XCTAssertEqual(projected.map(\.element.role), [.user, .assistant],
                       "含 scheduledSurface 的完成态消息绝不能被误判为空行过滤掉")
    }

    /// Pass 2 P2-4: (a) Immediate ack before primary model body arrives must NOT block mid-stream steering;
    /// (b) When an active run fails, an already-shown pending supplement bubble must NOT vanish from the transcript.
    func testPass2_ImmediateAckAllowsPreBodySteeringAndFailedRunKeepsFollowupBubble() async throws {
        // (a) Immediate ack in streaming mode before primary body must still fire `onSupplement`.
        do {
            let transport = ControlledTransport([
                .init(ttftMs: 4000, chunks: ["不会到达"]),
                .init(ttftMs: 30, chunks: ["收到纠偏后的回复。"])
            ])
            let (workspace, root, suite, _, _) = try makeIsolatedWorkspace(
                messageCount: 0, memoryCount: 0, transport: transport, toolsEnabled: true
            )
            defer {
                workspace.stopAll()
                UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
                try? FileManager.default.removeItem(at: root)
            }
            let owner = try XCTUnwrap(workspace.selectedID)
            workspace.settings.replyDeliveryMode = .streaming
            workspace.draft = "帮我查一件事"
            workspace.send()
            let token = try XCTUnwrap(workspace.selectedConversationActiveTasks.first?.token)
            var supplementWokeCount = 0
            let originalWake = workspace.activeTasks[token]?.run.onSupplement
            workspace.activeTasks[token]?.run.onSupplement = {
                supplementWokeCount += 1
                originalWake?()
            }
            // Simulate immediate ack written to reply.text BEFORE primary model's first body arrives.
            workspace.applyPublishedImmediateAck("好的，我这就去看看。", conversationID: owner, token: token, isAddition: false)
            XCTAssertFalse(workspace.activeTasks[token]?.hasMainVisibleBodyArrived ?? true)

            workspace.draft = "等等，先别查那个了"
            workspace.send()
            XCTAssertEqual(supplementWokeCount, 1,
                           "主模型首字到达前的 immediateAck 绝不能锁死流式纠偏中断")
        }

        // (b) When an active run fails WITHOUT consuming a pending supplement (e.g. non-tool run fails),
        // the already-shown pending supplement bubble stays visible in the transcript instead of vanishing.
        do {
            let root = URL.temporaryDirectory.appendingPathComponent("amber-fail-sup-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let suite = "amber.fail.sup.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer {
                UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
                try? FileManager.default.removeItem(at: root)
            }
            let settings = DesktopSettings(defaults: defaults, credentials: DesktopMemoryCredentials())
            var config = DesktopProviderConfiguration(name: "FailStub", kind: .openAI, baseURL: "http://127.0.0.1:1/v1", modelID: "gpt-5.4")
            config.models[0].contextWindowTokens = 128_000
            try settings.saveProvider(config, apiKey: "k")
            settings.selectModel(config.models[0].id)
            final class ManualFailProvider: DesktopTextProvider {
                var lastRun: DesktopGeneration?
                func userMessage(id: UUID, text: String, attachments: [DesktopMessageAttachment]) throws -> DesktopMessage {
                    DesktopMessage(id: id, role: .user, text: text)
                }
                func start(configuration: DesktopProviderConfiguration, apiKey: String, messages: [DesktopMessage], responseID: UUID) throws -> DesktopGeneration {
                    let run = DesktopGeneration()
                    lastRun = run
                    return run
                }
            }
            let stub = ManualFailProvider()
            let conv = DesktopConversation(title: "失败保留追问", messages: [])
            let workspace = DesktopWorkspace(
                settings: settings,
                storage: DesktopMemoryConversationStorage([conv]),
                provider: stub,
                initialConversations: [conv]
            )
            defer { workspace.stopAll() }
            let owner = try XCTUnwrap(workspace.selectedID)
            workspace.draft = "执行一个会失败的任务"
            workspace.send()
            workspace.draft = "已经发出的追问气泡"
            workspace.send()
            XCTAssertEqual(workspace.pendingFollowupBubbles(in: owner).map(\.text), ["已经发出的追问气泡"])

            stub.lastRun?.yield(.failed("upstream 503 unavailable"))
            for _ in 0..<150 where workspace.isGenerating {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertEqual(workspace.selectedConversation?.messages.last?.state, .failed)
            XCTAssertTrue(workspace.pendingFollowupBubbles(in: owner).isEmpty,
                          "失败回合遗留的追问不应留在底部活跃 followups 槽位，避免后续新回合被劫持")
            let stalledAfterFailure = workspace.anchoredStalledSupplements(in: owner)
            XCTAssertEqual(stalledAfterFailure.map(\.message.text), ["已经发出的追问气泡"],
                           "运行失败后，已展示在对话流里的追问气泡必须原地锚定保留，绝不能突然消失")
            XCTAssertNil(workspace.liveTrailingStatusInfo(in: owner, hasPendingFollowups: false),
                         "无运行任务且未进入自动衔接时，失败后尾部不得残留假脉冲状态行")

            // Start Run 2: stalled supplement S1 must stay chronologically anchored after Run 1's failed
            // assistant message, NEVER float under Run 2, and NEVER hijack Run 2's streaming placeholder.
            workspace.draft = "开启新一轮对话"
            workspace.send()
            let run2Messages = try XCTUnwrap(workspace.selectedConversation?.messages)
            let projected = DesktopTranscriptTurnGrouping.projectRows(
                messages: run2Messages,
                hidesToolCalls: workspace.settings.hidesToolCalls,
                hidesThinking: workspace.settings.thinkingDisplayMode == .hidden,
                activeOwnedGroups: workspace.activeOwnedMessageGroups(in: owner)
            )
            let decorated: [DesktopTranscriptRows.Element] = projected.map { ($0.offset, $0.element, nil, false) }
            var rows = DesktopTranscriptRows(prefix: Array(decorated.dropLast()), tail: decorated.last)
            DesktopTranscript.spliceAnchoredStalledSupplements(
                workspace.anchoredStalledSupplements(in: owner),
                into: &rows,
                allMessages: run2Messages,
                baseOffset: run2Messages.count
            )
            XCTAssertEqual(
                rows.map { "\($0.element.role.rawValue):\($0.element.text)" },
                [
                    "user:执行一个会失败的任务",
                    "assistant:",
                    "user:已经发出的追问气泡",
                    "user:开启新一轮对话",
                    "assistant:"
                ],
                "失败回合遗留的追问 S1 必须留在 Turn 1 与 Turn 2 之间，绝不能漂浮到 Turn 2 底部"
            )
            XCTAssertNil(workspace.pendingFollowupTargetRunID(in: owner),
                         "无活跃追问时 followupRunID 必须为 nil")
            XCTAssertEqual(rows.tail?.element.role, .assistant)
            XCTAssertEqual(rows.tail?.element.state, .streaming,
                           "新一轮流式占位必须留在 rows.tail，不得被遗留追问搬移劫持")
            XCTAssertNil(workspace.liveTrailingStatusInfo(in: owner, hasPendingFollowups: false),
                         "无活跃追问时不得把新一轮流式状态改写成『已收到补充』")
        }
    }

    /// Pass 2 Post-Fix P2-3: `isEmptyStreamingAssistantPlaceholder` must recognize non-empty text stored
    /// in `parts` or `canonicalJSON` in non-segmented streaming mode.
    func testPass2PostFix_EmptyStreamingPlaceholderRespectsPartsAndCanonicalText() throws {
        let suite = "amber.placeholder.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let settings = DesktopSettings(defaults: defaults, credentials: DesktopMemoryCredentials())
        settings.replyDeliveryMode = .streaming

        let emptyStreaming = DesktopMessage(role: .assistant, text: "", state: .streaming)
        XCTAssertTrue(DesktopTranscript.isEmptyStreamingAssistantPlaceholder(emptyStreaming, settings: settings))

        let withTextPart = DesktopMessage(
            role: .assistant,
            text: "",
            state: .streaming,
            parts: [.text("仅在 parts 里的流式正文")]
        )
        XCTAssertFalse(
            DesktopTranscript.isEmptyStreamingAssistantPlaceholder(withTextPart, settings: settings),
            "非分段流式下 parts(.text) 非空时绝不能被误判为空占位"
        )

        let canonicalObj: [String: Any] = [
            "role": "assistant",
            "parts": [["type": "text", "text": "仅在 canonicalJSON 里的流式正文"]]
        ]
        let canonical = String(decoding: try JSONSerialization.data(withJSONObject: canonicalObj), as: UTF8.self)
        let withCanonicalText = DesktopMessage(
            role: .assistant,
            text: "",
            state: .streaming,
            canonicalJSON: canonical
        )
        XCTAssertFalse(
            DesktopTranscript.isEmptyStreamingAssistantPlaceholder(withCanonicalText, settings: settings),
            "非分段流式下 canonicalJSON 文本 part 非空时绝不能被误判为空占位"
        )
    }
}
