#if DEBUG && canImport(Shared) && !AMBER_MAC_PREVIEW
import XCTest
@preconcurrency import Shared
@testable import AmberMac

@MainActor final class DesktopStalledRequestRecoveryTests: XCTestCase {
    /// Deterministic streaming transport for reproducing stuck model requests and testing recovery.
    private final class ScriptedStreamingTransport: IOSAgentTextProvider, IOSAgentStreamingProvider, @unchecked Sendable {
        enum Behavior: @unchecked Sendable {
            case narrationAndTool(narration: String, callID: String, toolName: String, args: String)
            case hangUntilCancelled
            case reply(String)
            case delayedReply(delayMs: Int, text: String)
            case reasoningThenDelayedReply(reasoning: String, delayMs: Int, text: String)
            case textThenDelayedFinish(firstText: String, delayMs: Int, secondText: String)
        }

        private let lock = NSLock()
        private var queue: [Behavior]
        private(set) var requestCount = 0
        private(set) var requestUserTexts: [[String]] = []

        init(_ behaviors: [Behavior]) {
            self.queue = behaviors
        }

        func waitUntilRequests(atLeast count: Int, timeoutSeconds: Double = 3.0) async -> Bool {
            let deadline = Date().addingTimeInterval(timeoutSeconds)
            while Date() < deadline {
                if lock.withLock({ requestCount >= count }) { return true }
                try? await Task.sleep(for: .milliseconds(10))
            }
            return lock.withLock { requestCount >= count }
        }

        func generateText(
            providerSetting: ProviderSetting,
            messages: [UIMessage],
            params: TextGenerationParams
        ) async throws -> MessageChunk {
            XCTFail("Expected streaming path")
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
            let users = messages
                .filter { $0.role == .user }
                .flatMap { $0.parts.compactMap { ($0 as? UIMessagePart.Text)?.text } }
            let behavior: Behavior = lock.withLock {
                requestCount += 1
                requestUserTexts.append(users)
                return queue.isEmpty ? .reply("默认完成。") : queue.removeFirst()
            }
            Task {
                do {
                    let bridge = DesktopProviderBridge.shared
                    switch behavior {
                    case let .narrationAndTool(narration, callID, toolName, args):
                        let textMsg = try bridge.messages(json: DesktopJSON.encode([
                            DesktopMessage(role: .assistant, text: narration)
                        ]))[0]
                        onChunk(MessageChunk(id: "n-\(UUID().uuidString)", model: params.model.modelId, choices: [
                            UIMessageChoice(index: 0, delta: textMsg, message: nil, finishReason: nil)
                        ], usage: nil))
                        let toolMsg = try bridge.toolInvocation(callId: callID, name: toolName, arguments: args)
                        onChunk(MessageChunk(id: "t-\(UUID().uuidString)", model: params.model.modelId, choices: [
                            UIMessageChoice(index: 0, delta: toolMsg, message: nil, finishReason: "tool_calls")
                        ], usage: nil))
                        onComplete()

                    case .hangUntilCancelled:
                        try await Task.sleep(for: .seconds(300))
                        onComplete()

                    case let .delayedReply(delayMs, text):
                        try await Task.sleep(for: .milliseconds(delayMs))
                        let msg = try bridge.messages(json: DesktopJSON.encode([
                            DesktopMessage(role: .assistant, text: text)
                        ]))[0]
                        onChunk(MessageChunk(id: "d-\(UUID().uuidString)", model: params.model.modelId, choices: [
                            UIMessageChoice(index: 0, delta: msg, message: nil, finishReason: "stop")
                        ], usage: nil))
                        onComplete()

                    case let .reasoningThenDelayedReply(reasoning, delayMs, text):
                        let rMsg = try bridge.messages(json: DesktopJSON.encode([
                            DesktopMessage(role: .assistant, text: "", reasoning: reasoning)
                        ]))[0]
                        onChunk(MessageChunk(id: "r-\(UUID().uuidString)", model: params.model.modelId, choices: [
                            UIMessageChoice(index: 0, delta: rMsg, message: nil, finishReason: nil)
                        ], usage: nil))
                        try await Task.sleep(for: .milliseconds(delayMs))
                        let msg = try bridge.messages(json: DesktopJSON.encode([
                            DesktopMessage(role: .assistant, text: text)
                        ]))[0]
                        onChunk(MessageChunk(id: "rt-\(UUID().uuidString)", model: params.model.modelId, choices: [
                            UIMessageChoice(index: 0, delta: msg, message: nil, finishReason: "stop")
                        ], usage: nil))
                        onComplete()

                    case let .textThenDelayedFinish(firstText, delayMs, secondText):
                        let t1 = try bridge.messages(json: DesktopJSON.encode([
                            DesktopMessage(role: .assistant, text: firstText)
                        ]))[0]
                        onChunk(MessageChunk(id: "p1-\(UUID().uuidString)", model: params.model.modelId, choices: [
                            UIMessageChoice(index: 0, delta: t1, message: nil, finishReason: nil)
                        ], usage: nil))
                        try await Task.sleep(for: .milliseconds(delayMs))
                        let t2 = try bridge.messages(json: DesktopJSON.encode([
                            DesktopMessage(role: .assistant, text: secondText)
                        ]))[0]
                        onChunk(MessageChunk(id: "p2-\(UUID().uuidString)", model: params.model.modelId, choices: [
                            UIMessageChoice(index: 0, delta: t2, message: nil, finishReason: "stop")
                        ], usage: nil))
                        onComplete()

                    case .reply(let text):
                        let msg = try bridge.messages(json: DesktopJSON.encode([
                            DesktopMessage(role: .assistant, text: text)
                        ]))[0]
                        onChunk(MessageChunk(id: "f-\(UUID().uuidString)", model: params.model.modelId, choices: [
                            UIMessageChoice(index: 0, delta: msg, message: nil, finishReason: "stop")
                        ], usage: nil))
                        onComplete()
                    }
                } catch is CancellationError {
                    onError(KotlinThrowable(message: "cancelled"))
                } catch {
                    onError(KotlinThrowable(message: error.localizedDescription))
                }
            }
            return nil
        }
    }

    private func makeWorkspace(
        transport: ScriptedStreamingTransport,
        replyDeliveryMode: DesktopReplyDeliveryMode = .streaming,
        retrySeconds: Double = 90,
        retryCount: Int = 2
    ) throws -> (workspace: DesktopWorkspace, root: URL, suite: String) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("amber-stalled-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let suite = "amber.stalled.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let credentials = DesktopMemoryCredentials()
        let settings = DesktopSettings(defaults: defaults, credentials: credentials)
        settings.replyDeliveryMode = replyDeliveryMode
        settings.modelNoResponseRetrySeconds = retrySeconds
        settings.modelNoResponseRetryCount = retryCount
        var config = DesktopProviderConfiguration(
            name: "Stub", kind: .openAI, baseURL: "http://127.0.0.1:1/v1", modelID: "gpt-5.4"
        )
        config.models[0].contextWindowTokens = 128_000
        try settings.saveProvider(config, apiKey: "test-key")
        settings.selectModel(config.models[0].id)

        let storage = DesktopKMPConversationStorage(
            directory: root.appendingPathComponent("conversations", isDirectory: true)
        )
        let files = DesktopWorkspaceFiles(directory: root.appendingPathComponent("files", isDirectory: true))
        let knowledge = DesktopKnowledgeStore(directory: root.appendingPathComponent("knowledge", isDirectory: true))
        let tasks = DesktopAgentTasks(directory: root.appendingPathComponent("tasks", isDirectory: true), defaults: defaults)
        tasks.toolsEnabled = true
        tasks.trustProfile = .fullAutonomy
        let mcp = DesktopMCPManager(store: DesktopMCPStore(defaults: defaults, credentials: credentials))
        let kmp = DesktopKMPProvider(settings: settings)
        let collaborations = DesktopCollaborations(settings: settings, provider: kmp)
        let searchSettings = DesktopSearchSettings(defaults: defaults, credentials: credentials)
        let agentProvider = DesktopAgentProvider(
            text: kmp,
            tasks: tasks,
            files: files,
            knowledge: knowledge,
            mcp: mcp,
            collaborations: collaborations,
            searchSettings: searchSettings
        )
        agentProvider.testTransport = transport
        let conv = DesktopConversation(title: "追问打断复现", messages: [])
        let workspace = DesktopWorkspace(
            settings: settings,
            storage: storage,
            provider: agentProvider,
            initialConversations: [conv],
            files: files,
            agentTasks: tasks,
            knowledge: knowledge,
            mcp: mcp,
            collaborations: collaborations,
            searchSettings: searchSettings
        )
        agentProvider.controlWorkspace = workspace
        return (workspace, root, suite)
    }

    private func waitUntilIdle(_ workspace: DesktopWorkspace, timeoutSeconds: Double = 4.0) async {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while (workspace.isGenerating || !workspace.queuedRequestTasks.isEmpty || !workspace.instructionQueue.isEmpty)
            && Date() < deadline {
            try? await Task.sleep(for: .milliseconds(15))
        }
    }

    /// Reproduces the production incident: Step 1 emitted narration + tool call, tool completed,
    /// Step 2 hung silently, and a user supplement must immediately interrupt Step 2
    /// rather than sitting in "待补充" because of Step 1's narration.
    func testSupplementInterruptsStalledRequestAfterPriorStepNarration() async throws {
        let transport = ScriptedStreamingTransport([
            .narrationAndTool(
                narration: "我先帮你查一下现在的时间。",
                callID: "time-1",
                toolName: DesktopCurrentTime.toolName,
                args: "{}"
            ),
            .hangUntilCancelled,
            .reply("收到你的补充，直接按新要求给你结论。")
        ])
        let (workspace, root, suite) = try makeWorkspace(transport: transport, replyDeliveryMode: .streaming)
        defer {
            workspace.stopAll()
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let owner = try XCTUnwrap(workspace.selectedID)

        workspace.draft = "帮我查一下时间"
        workspace.send()

        let reachedStep2 = await transport.waitUntilRequests(atLeast: 2, timeoutSeconds: 4.0)
        XCTAssertTrue(reachedStep2, "应该已进入工具完成后的第二次模型请求")
        try await Task.sleep(for: .milliseconds(80))

        // While Step 2 is silently waiting, status line should show colloquial waiting phrase.
        let activeToken = try XCTUnwrap(workspace.selectedConversationActiveTasks.first?.token)
        XCTAssertEqual(workspace.activeModelWaitPhrases[activeToken], "在等对面回话呢…")

        workspace.draft = "不用等了，直接按新方向答复我"
        workspace.send()

        let reachedStep3 = await transport.waitUntilRequests(atLeast: 3, timeoutSeconds: 3.0)
        XCTAssertTrue(reachedStep3, "前一步工具旁白不应阻止追加消息打断当前无输出的卡住请求")

        await waitUntilIdle(workspace)
        XCTAssertFalse(workspace.isGenerating)
        XCTAssertTrue(workspace.pendingFollowupBubbles(in: owner).isEmpty)
        let texts = (workspace.selectedConversation?.messages ?? []).map(\.text)
        XCTAssertTrue(texts.contains(where: { $0.contains("按新要求给你结论") }), "打断后新请求应带上补充并完成回复: \(texts)")
    }

    /// When the CURRENT model request (Step 2) has already emitted visible body text,
    /// a user supplement must NOT abort it mid-stream; it waits cleanly for the boundary.
    func testSupplementDoesNotInterruptWhenCurrentRequestAlreadyOutputtingBody() async throws {
        let transport = ScriptedStreamingTransport([
            .narrationAndTool(
                narration: "我先看一下时间。",
                callID: "time-2",
                toolName: DesktopCurrentTime.toolName,
                args: "{}"
            ),
            .textThenDelayedFinish(firstText: "查到了，这是第二步正文前半句。", delayMs: 250, secondText: "这是后半句。"),
            .reply("这是收到补充后的下一句回答。")
        ])
        let (workspace, root, suite) = try makeWorkspace(transport: transport, replyDeliveryMode: .streaming)
        defer {
            workspace.stopAll()
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }

        workspace.draft = "帮我看时间"
        workspace.send()

        // Wait until Step 2's own visible body text appears in the transcript.
        let deadline = Date().addingTimeInterval(4.0)
        while Date() < deadline {
            if (workspace.selectedConversation?.messages ?? []).contains(where: { $0.text.contains("第二步正文前半句") }) {
                break
            }
            try await Task.sleep(for: .milliseconds(15))
        }
        XCTAssertTrue(
            (workspace.selectedConversation?.messages ?? []).contains(where: { $0.text.contains("第二步正文前半句") }),
            "第二步正文应已落到对话流"
        )

        workspace.draft = "顺便补充一点"
        workspace.send()

        await waitUntilIdle(workspace)
        let texts = (workspace.selectedConversation?.messages ?? []).map(\.text)
        XCTAssertTrue(texts.contains(where: { $0.contains("第二步正文前半句") && $0.contains("这是后半句。") }),
                      "当前请求已在输出正文时不应被打断: \(texts)")
        XCTAssertTrue(texts.contains(where: { $0.contains("收到补充后的下一句回答") }),
                      "当前请求自然结束后应接着处理补充: \(texts)")
    }

    /// Silent model requests auto-retry up to `retryCount` times after `retrySeconds`.
    /// Once retries are exhausted, the final attempt keeps waiting and succeeds instead of failing.
    func testNoResponseAutoRetriesThenKeepsWaitingWithoutFailing() async throws {
        let transport = ScriptedStreamingTransport([
            .hangUntilCancelled, // Attempt 1 -> times out at 120ms -> retry 1
            .hangUntilCancelled, // Attempt 2 -> times out at 120ms -> retry 2 (exhausted)
            .delayedReply(delayMs: 320, text: "重连后虽然慢了一点，但最终正常回来了。") // Attempt 3 -> waits past 120ms without failing!
        ])
        let (workspace, root, suite) = try makeWorkspace(
            transport: transport,
            replyDeliveryMode: .streaming,
            retrySeconds: 0.12,
            retryCount: 2
        )
        defer {
            workspace.stopAll()
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }

        workspace.draft = "你好，测试超时重试"
        workspace.send()

        let reachedAttempt3 = await transport.waitUntilRequests(atLeast: 3, timeoutSeconds: 3.0)
        XCTAssertTrue(reachedAttempt3, "超过无响应时长后应自动发起第 2、3 次尝试")

        // Give MainActor status callback a tick to reflect retries-exhausted waiting phrase.
        try await Task.sleep(for: .milliseconds(30))
        if let token = workspace.selectedConversationActiveTasks.first?.token {
            XCTAssertEqual(workspace.activeModelWaitPhrases[token], "对面回得有点慢，还在等回话呢…")
        }

        await waitUntilIdle(workspace, timeoutSeconds: 4.0)
        XCTAssertEqual(transport.requestCount, 3, "重试次数用完后不得继续无限重试，而应耐心等待最后一次请求")
        XCTAssertNil(workspace.errorMessage, "重试用完后继续等待并成功时，任务不应失败")
        XCTAssertEqual(workspace.selectedConversation?.messages.last?.state, .complete)
        XCTAssertTrue(workspace.selectedConversation?.messages.last?.text.contains("最终正常回来了") == true)
    }

    /// Thinking/reasoning counts as a valid response and MUST disarm the no-response retry timer.
    func testReasoningCountsAsResponseAndPreventsAutoRetry() async throws {
        let transport = ScriptedStreamingTransport([
            .reasoningThenDelayedReply(reasoning: "正在认真思考这个问题…", delayMs: 280, text: "想好了，这是答案。")
        ])
        let (workspace, root, suite) = try makeWorkspace(
            transport: transport,
            replyDeliveryMode: .streaming,
            retrySeconds: 0.10,
            retryCount: 2
        )
        defer {
            workspace.stopAll()
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }

        workspace.draft = "帮我想个方案"
        workspace.send()

        await waitUntilIdle(workspace, timeoutSeconds: 4.0)
        XCTAssertEqual(transport.requestCount, 1, "已收到思考输出时算作已有响应，绝不能触发无响应自动重试")
        XCTAssertEqual(workspace.selectedConversation?.messages.last?.text, "想好了，这是答案。")
    }

    /// Partial body output already received MUST disarm the no-response retry timer.
    func testPartialTextOutputPreventsAutoRetry() async throws {
        let transport = ScriptedStreamingTransport([
            .textThenDelayedFinish(firstText: "前半段已经出来了，", delayMs: 280, secondText: "后半段接着来。")
        ])
        let (workspace, root, suite) = try makeWorkspace(
            transport: transport,
            replyDeliveryMode: .streaming,
            retrySeconds: 0.10,
            retryCount: 2
        )
        defer {
            workspace.stopAll()
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }

        workspace.draft = "慢慢写一段"
        workspace.send()

        await waitUntilIdle(workspace, timeoutSeconds: 4.0)
        XCTAssertEqual(transport.requestCount, 1, "已有输出时不得触发无响应自动重试")
        XCTAssertEqual(workspace.selectedConversation?.messages.last?.text, "前半段已经出来了，后半段接着来。")
    }

    /// Retry timeout and count have 90s/2 defaults, persist in DesktopSettings, and are adjustable via app_config("execution").
    func testSettingsAndAppConfigAdjustModelNoResponseRetryPolicy() async throws {
        let transport = ScriptedStreamingTransport([.reply("ok")])
        let (workspace, root, suite) = try makeWorkspace(transport: transport)
        defer {
            workspace.stopAll()
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }

        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let fresh = DesktopSettings(defaults: UserDefaults(suiteName: suite + ".fresh")!, credentials: DesktopMemoryCredentials())
        defer { UserDefaults(suiteName: suite + ".fresh")?.removePersistentDomain(forName: suite + ".fresh") }
        XCTAssertEqual(fresh.modelNoResponseRetrySeconds, 90)
        XCTAssertEqual(fresh.modelNoResponseRetryCount, 2)

        let res = try await workspace.manageAppConfig(
            domain: "execution",
            action: "set",
            arguments: ["values": ["modelNoResponseRetrySeconds": 150.0, "modelNoResponseRetryCount": 4]]
        )
        XCTAssertEqual(res["ok"] as? Bool, true)
        XCTAssertEqual(workspace.settings.modelNoResponseRetrySeconds, 150)
        XCTAssertEqual(workspace.settings.modelNoResponseRetryCount, 4)

        let reloaded = DesktopSettings(defaults: defaults, credentials: DesktopMemoryCredentials())
        XCTAssertEqual(reloaded.modelNoResponseRetrySeconds, 150)
        XCTAssertEqual(reloaded.modelNoResponseRetryCount, 4)
    }

    /// Colloquial waiting status line shows natural Chinese waiting text and never exposes technical jargon.
    func testColloquialModelWaitStatusPlacement() {
        let waiting = DesktopHumanStatusPhrase.modelWaitingPhrase(for: .waiting)
        let retrying = DesktopHumanStatusPhrase.modelWaitingPhrase(for: .retrying(attempt: 1, exhausted: false))
        let exhausted = DesktopHumanStatusPhrase.modelWaitingPhrase(for: .retrying(attempt: 2, exhausted: true))
        XCTAssertEqual(waiting, "在等对面回话呢…")
        XCTAssertEqual(retrying, "等久了没回音，我重新问一下…")
        XCTAssertEqual(exhausted, "对面回得有点慢，还在等回话呢…")
        XCTAssertNil(DesktopHumanStatusPhrase.modelWaitingPhrase(for: .responded))
        XCTAssertNil(DesktopHumanStatusPhrase.modelWaitingPhrase(for: .idle))

        // After a completed tool turn, waiting on the next model turn displays the colloquial waiting phrase.
        let completedTool = DesktopToolCall(id: "t1", name: DesktopCurrentTime.toolName, status: .complete)
        let placement = DesktopHumanStatusPhrase.resolvePlacement(
            isStreaming: true,
            isTaskStopping: false,
            hidesToolCalls: false,
            hasVisibleTools: true,
            hasAnyToolActivity: true,
            activeTools: [completedTool],
            personaPhrase: nil,
            hasReasoning: false,
            hasVisibleReplyText: true,
            isBufferingFirstSegment: false,
            isSegmented: true,
            fallbackPhrase: nil,
            modelWaitingPhrase: waiting,
            isModelWaitingRetry: false
        )
        XCTAssertEqual(placement, .header("在等对面回话呢…"))

        // While a tool is actively running, the running tool phrase still takes priority over model waiting.
        let runningTool = DesktopToolCall(id: "t2", name: "search_web", status: .running)
        let runningPlacement = DesktopHumanStatusPhrase.resolvePlacement(
            isStreaming: true,
            isTaskStopping: false,
            hidesToolCalls: true,
            hasVisibleTools: true,
            hasAnyToolActivity: true,
            activeTools: [runningTool],
            personaPhrase: nil,
            hasReasoning: false,
            hasVisibleReplyText: false,
            isBufferingFirstSegment: false,
            isSegmented: true,
            fallbackPhrase: nil,
            modelWaitingPhrase: waiting,
            isModelWaitingRetry: false
        )
        XCTAssertNotEqual(runningPlacement, .header("在等对面回话呢…"))
    }

    /// P1-2: Plain-text KMP cancellation (where Kotlin throws CancellationException without calling
    /// onComplete/onError) must immediately exit the internal retry/stream task without hanging or retrying
    /// across all three phases: no-response wait, after text output, and final wait (no timer).
    func testKMPPlainTextCancellationDoesNotHangOrRetry() async throws {
        final class SilentCancelStreamingProvider: IOSAgentTextProvider, IOSAgentStreamingProvider, @unchecked Sendable {
            enum Mode { case silentWait, emitTextThenWait }
            let mode: Mode
            private let lock = NSLock()
            private(set) var requestCount = 0

            init(mode: Mode) { self.mode = mode }

            func generateText(
                providerSetting: ProviderSetting,
                messages: [UIMessage],
                params: TextGenerationParams
            ) async throws -> MessageChunk {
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
                lock.withLock { requestCount += 1 }
                if mode == .emitTextThenWait {
                    let bridge = DesktopProviderBridge.shared
                    if let msg = try? bridge.messages(json: DesktopJSON.encode([
                        DesktopMessage(role: .assistant, text: "已经收到前半句正文")
                    ])).first {
                        onChunk(MessageChunk(id: "c-\(UUID().uuidString)", model: params.model.modelId, choices: [
                            UIMessageChoice(index: 0, delta: msg, message: nil, finishReason: nil)
                        ], usage: nil))
                    }
                }
                // Deliberately never calls onComplete or onError (mirrors Kotlin CancellationException behavior).
                return nil
            }
        }

        func runCase(mode: SilentCancelStreamingProvider.Mode, retrySeconds: Double, retryCount: Int, label: String) async throws {
            let suite = "amber.kmp.cancel.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
            let settings = DesktopSettings(defaults: defaults, credentials: DesktopMemoryCredentials())
            settings.modelNoResponseRetrySeconds = retrySeconds
            settings.modelNoResponseRetryCount = retryCount
            let config = DesktopProviderConfiguration(
                name: "Stub", kind: .openAI, baseURL: "http://127.0.0.1:1/v1", modelID: "gpt-5.4"
            )
            let kmp = DesktopKMPProvider(settings: settings)
            let fake = SilentCancelStreamingProvider(mode: mode)
            kmp.testStreamingProvider = fake

            let input = [DesktopMessage(role: .user, text: "测试取消-\(label)")]
            let run = try kmp.start(configuration: config, apiKey: "test-key", messages: input, responseID: UUID())
            var states: [DesktopModelWaitState] = []
            run.onModelWaitStateChanged = { state in states.append(state) }

            let startedDeadline = Date().addingTimeInterval(2.0)
            while fake.requestCount == 0 && Date() < startedDeadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertEqual(fake.requestCount, 1, "\(label): 应已启动首轮 KMP 请求")
            if mode == .emitTextThenWait {
                let textDeadline = Date().addingTimeInterval(2.0)
                while !states.contains(.responded) && Date() < textDeadline {
                    try await Task.sleep(for: .milliseconds(10))
                }
                XCTAssertTrue(states.contains(.responded), "\(label): 取消前应已收到正文响应")
            }

            run.cancel()

            // Wait for internal startKMP task to finish and call run.endModelRequest -> .idle.
            let exitDeadline = Date().addingTimeInterval(2.0)
            while states.last != .idle && Date() < exitDeadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertEqual(states.last, .idle, "\(label): 取消后内部 KMP 请求任务必须退出而不是悬挂，states=\(states)")

            // Sleep past retrySeconds to verify no retry is ever launched after cancel.
            try await Task.sleep(for: .milliseconds(220))
            XCTAssertEqual(fake.requestCount, 1, "\(label): 取消后绝不能再次发起重试请求")
        }

        try await runCase(mode: .silentWait, retrySeconds: 0.12, retryCount: 2, label: "no-response-with-retries")
        try await runCase(mode: .emitTextThenWait, retrySeconds: 0.12, retryCount: 2, label: "after-body-text")
        try await runCase(mode: .silentWait, retrySeconds: 0.12, retryCount: 0, label: "final-wait-no-timer")
    }
}
#endif
