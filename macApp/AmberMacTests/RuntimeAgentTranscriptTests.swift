import XCTest
@testable import AmberMac

@MainActor final class RuntimeAgentTranscriptTests: XCTestCase {
    private final class Provider: DesktopTextProvider {
        var runs: [DesktopGeneration] = []
        var messages: [[DesktopMessage]] = []
        var responseIDs: [UUID] = []
        var contexts: [DesktopRunContext?] = []
        var asynchronousCancellation = false
        private func begin(_ input: [DesktopMessage], responseID: UUID, context: DesktopRunContext?) -> DesktopGeneration {
            let run = DesktopGeneration(cancellationCompletesAsynchronously: asynchronousCancellation)
            runs.append(run); messages.append(input); responseIDs.append(responseID); contexts.append(context)
            return run
        }
        func start(configuration: DesktopProviderConfiguration, apiKey: String, messages: [DesktopMessage], responseID: UUID) throws -> DesktopGeneration {
            begin(messages, responseID: responseID, context: nil)
        }
        func start(configuration: DesktopProviderConfiguration, apiKey: String, messages: [DesktopMessage], responseID: UUID, context: DesktopRunContext) throws -> DesktopGeneration {
            begin(messages, responseID: responseID, context: context)
        }
    }
    private func setup(_ conversation: DesktopConversation, toolsEnabled: Bool = true,
        subagentsEnabled: Bool = false) throws -> (DesktopWorkspace, Provider, DesktopMemoryConversationStorage) {
        let defaults = UserDefaults(suiteName: "amber.agent-transcript.\(UUID().uuidString)")!
        let settings = DesktopSettings(defaults: defaults, credentials: DesktopMemoryCredentials())
        var config = settings.selectedProvider!
        config.modelID = "test-model"
        try settings.saveProvider(config, apiKey: "test-key")
        let provider = Provider()
        let storage = DesktopMemoryConversationStorage([conversation])
        let tasks = DesktopAgentTasks(defaults: defaults)
        tasks.toolsEnabled = toolsEnabled
        tasks.subagentsEnabled = subagentsEnabled
        return (DesktopWorkspace(settings: settings, storage: storage, provider: provider,
            initialConversations: [conversation], agentTasks: tasks), provider, storage)
    }

    func testMultipleToolTurnsReplaceOnlyRunSuffixAndTerminalTargetsLastAssistant() async throws {
        let original = DesktopConversation(messages: [DesktopMessage(role: .user, text: "old"), DesktopMessage(role: .assistant, text: "old answer")])
        let (workspace, provider, storage) = try setup(original)
        workspace.draft = "read file"
        workspace.send()
        let prefix = try XCTUnwrap(workspace.selectedConversation).messages.dropLast()
        XCTAssertEqual(provider.contexts[0]?.conversationID, original.id)
        XCTAssertEqual(provider.contexts[0]?.toolsEnabled, true)
        let toolTurn = DesktopMessage(id: provider.responseIDs[0], role: .assistant, text: "reading", canonicalJSON: "tool-call-payload")
        let final = DesktopMessage(role: .assistant, text: "file result", state: .streaming, canonicalJSON: "final-payload")
        provider.runs[0].yield(.transcript([toolTurn, final]))
        provider.runs[0].yield(.complete)
        workspace.stop()
        _ = await workspace.flush()
        let saved = try XCTUnwrap(storage.values.first)
        XCTAssertEqual(Array(saved.messages.prefix(prefix.count)), Array(prefix))
        XCTAssertEqual(saved.messages.suffix(2).map(\.id), [toolTurn.id, final.id])
        XCTAssertEqual(saved.messages.last?.state, .complete)
        XCTAssertEqual(saved.messages.last?.canonicalJSON, "final-payload")
        XCTAssertFalse(workspace.isGenerating)
    }

    func testSubagentOnlyGenerationKeepsOrdinaryToolsOffButEnablesEngine() async throws {
        let original = DesktopConversation(messages: [DesktopMessage(role: .user, text: "old")])
        let (workspace, provider, _) = try setup(original, toolsEnabled: false, subagentsEnabled: true)
        workspace.draft = "dispatch a read-only sub-agent"
        workspace.send()

        let context = try XCTUnwrap(provider.contexts.first ?? nil)
        XCTAssertFalse(context.toolsEnabled)
        XCTAssertTrue(context.subagentsEnabled)
        XCTAssertTrue(context.engineEnabled)

        workspace.stop()
        _ = await workspace.flush()
    }

    func testStopDrainsAcceptedTranscriptAndRejectsLateReplacement() async throws {
        let original = DesktopConversation(messages: [DesktopMessage(role: .user, text: "original")])
        let (workspace, provider, storage) = try setup(original)
        workspace.draft = "tools"
        workspace.send()
        let accepted = DesktopMessage(role: .assistant, text: "accepted final part", state: .streaming)
        provider.runs[0].yield(.transcript([accepted]))
        workspace.stop()
        provider.runs[0].yield(.transcript([DesktopMessage(role: .assistant, text: "late")]))
        _ = await workspace.flush()
        XCTAssertEqual(storage.values.first?.messages.last?.id, accepted.id)
        XCTAssertEqual(storage.values.first?.messages.last?.state, .cancelled)
        XCTAssertEqual(workspace.selectedConversation?.messages.last?.text, "accepted final part")
        XCTAssertFalse(workspace.isGenerating)
    }

    func testAsyncStopWaitsForFinalCanonicalTranscriptBeforeFlush() async throws {
        let original = DesktopConversation(messages: [DesktopMessage(role: .user, text: "old")])
        let (workspace, provider, storage) = try setup(original)
        provider.asynchronousCancellation = true
        workspace.draft = "tools"
        workspace.send()
        workspace.stop()
        XCTAssertTrue(workspace.isStopping)
        XCTAssertTrue(workspace.isGenerating)
        let final = DesktopMessage(id: provider.responseIDs[0], role: .assistant,
            text: "accepted after cancellation request", state: .streaming, canonicalJSON: "final-accepted-parts")
        provider.runs[0].yield(.transcript([final]))
        provider.runs[0].yield(.cancelled)
        _ = await workspace.flush()
        XCTAssertFalse(workspace.isGenerating)
        XCTAssertFalse(workspace.isStopping)
        XCTAssertEqual(storage.values.first?.messages.last?.canonicalJSON, "final-accepted-parts")
        XCTAssertEqual(storage.values.first?.messages.last?.state, .cancelled)
    }

    func testDeletingAsynchronouslyStoppingOwnerDoesNotBlockNextConversation() async throws {
        let original = DesktopConversation()
        let (workspace, provider, storage) = try setup(original)
        provider.asynchronousCancellation = true
        workspace.draft = "tools"
        workspace.send()
        workspace.delete(original.id)
        provider.runs[0].yield(.transcript([DesktopMessage(role: .assistant, text: "late")]))
        provider.runs[0].yield(.cancelled)
        _ = await workspace.flush()
        XCTAssertFalse(workspace.isGenerating)
        XCTAssertFalse(workspace.isStopping)
        XCTAssertTrue(workspace.conversations.isEmpty)
        XCTAssertTrue(storage.values.isEmpty)
        workspace.createConversation()
        XCTAssertNotEqual(workspace.selectedID, original.id)
    }

    func testAgentProjectionOnlyMarksTrailingAssistantAsStreaming() {
        for role in [DesktopMessageRole.user, .assistant, .system, .tool] {
            XCTAssertEqual(DesktopMessageState.agentProjection(role: role, isLast: true),
                role == .assistant ? .streaming : .complete)
            XCTAssertEqual(DesktopMessageState.agentProjection(role: role, isLast: false), .complete)
        }
    }

    func testCancellingAfterDurableSteerKeepsCompletedTurnAndRetryableReply() async throws {
        let original = DesktopConversation()
        let (workspace, provider, storage) = try setup(original)
        provider.asynchronousCancellation = true
        let sync = try captureChatSyncQueue(workspace)
        workspace.draft = "first tool request"; workspace.send()
        workspace.draft = "accepted follow-up"; workspace.queueInstruction()
        let context = try XCTUnwrap(provider.contexts.first ?? nil)
        let leased = await context.drainSteer?()
        let queuedUser = try XCTUnwrap(leased?.first)
        let priorAssistant = DesktopMessage(id: provider.responseIDs[0], role: .assistant, text: "completed tool turn")
        var projected = [priorAssistant, queuedUser]
        for index in projected.indices {
            projected[index].state = .agentProjection(role: projected[index].role, isLast: index == projected.count - 1)
        }
        let acknowledged = await context.persistTurns?(projected)
        XCTAssertEqual(acknowledged, true)
        XCTAssertTrue(workspace.selectedQueuedMessages.isEmpty)

        workspace.stop()
        provider.runs[0].yield(.transcript(projected))
        provider.runs[0].yield(.cancelled)
        let flushed = await workspace.flush()
        XCTAssertTrue(flushed)
        let saved = try XCTUnwrap(storage.values.first)
        XCTAssertEqual(saved.messages.first(where: { $0.id == priorAssistant.id })?.state, .complete)
        XCTAssertEqual(saved.messages.first(where: { $0.id == queuedUser.id })?.state, .complete)
        let queued = sync.defaults.dictionary(forKey: sync.syncKey("chat.pending"))
        XCTAssertNotNil(queued?[queuedUser.id.uuidString.lowercased()])
        XCTAssertNil(queued?[priorAssistant.id.uuidString.lowercased()])
        let reply = try XCTUnwrap(saved.messages.last)
        XCTAssertEqual(reply.role, .assistant)
        XCTAssertEqual(reply.state, .cancelled)
        XCTAssertTrue(reply.text.isEmpty)
        XCTAssertNotEqual(reply.id, priorAssistant.id)

        let retry = try XCTUnwrap(workspace.retry())
        await retry.value
        XCTAssertEqual(provider.messages.count, 2)
        XCTAssertEqual(provider.messages[1].filter { $0.id == queuedUser.id }.count, 1)
        XCTAssertEqual(provider.messages[1].first(where: { $0.id == priorAssistant.id })?.text, priorAssistant.text)
        provider.runs[1].yield(.cancelled)
        _ = await workspace.flush()
    }

    func testKnowledgeContextIsInjectedAndUnreadableStorePreventsProviderCall() async throws {
        let original = DesktopConversation()
        let (workspace, provider, _) = try setup(original)
        try workspace.knowledge.saveSoul("Use concise Chinese answers.")
        workspace.draft = "hello"
        workspace.send()
        XCTAssertTrue(provider.messages[0].first?.text.contains("Use concise Chinese answers.") == true)
        workspace.stop()
        let memoryDirectory = workspace.knowledge.directory.appendingPathComponent("memories", isDirectory: true)
        try FileManager.default.createDirectory(at: memoryDirectory, withIntermediateDirectories: true)
        try Data("corrupt".utf8).write(to: memoryDirectory.appendingPathComponent("memories.json"))
        XCTAssertThrowsError(try workspace.knowledge.reload())
        workspace.draft = "must not omit knowledge silently"
        workspace.send()
        XCTAssertEqual(provider.runs.count, 1)
        XCTAssertTrue(workspace.errorMessage?.contains("读取本地知识上下文失败") == true)
        XCTAssertEqual(workspace.selectedConversation?.messages.last?.state, .failed)
        _ = await workspace.flush()
    }

    func testCompactedInputNeverReplacesCanonicalHistoryDuringToolTurns() async throws {
        let original = DesktopConversation(messages: (0..<8).map {
            DesktopMessage(role: $0.isMultiple(of: 2) ? .user : .assistant,
                text: "turn \($0) " + String(repeating: "long original history ", count: 50))
        })
        let (workspace, provider, _) = try setup(original)
        workspace.requestInsight(.compact)
        while provider.runs.isEmpty { await Task.yield() }
        XCTAssertNil(provider.contexts[0])
        provider.runs[0].yield(.snapshot(text: "Retained goals.", reasoning: ""))
        provider.runs[0].yield(.complete)
        await workspace.insights.waitUntilIdle(original.id)
        workspace.draft = "continue tools"
        workspace.send()
        XCTAssertLessThan(provider.messages[1].count, original.messages.count)
        // v2 handoffs travel as a user turn, so the Claude path cannot flatten them into the system prompt.
        XCTAssertEqual(provider.messages[1].first(where: { $0.role != .system })?.role, .user)
        let final = DesktopMessage(id: provider.responseIDs[1], role: .assistant, text: "new final")
        provider.runs[1].yield(.transcript([final]))
        provider.runs[1].yield(.complete)
        workspace.stop()
        XCTAssertEqual(Array(workspace.selectedConversation!.messages.prefix(original.messages.count)), original.messages)
        XCTAssertEqual(workspace.selectedConversation?.messages.count, original.messages.count + 2)
        _ = await workspace.flush()
    }

    func testRelaunchMarksMultipleConcurrentStreamingTasksInSameConversationAsCancelled() async throws {
        let streamingA = DesktopMessage(role: .assistant, text: "任务A未完成部分", state: .streaming)
        let streamingB = DesktopMessage(role: .assistant, text: "任务B未完成部分", state: .streaming)
        let stored = DesktopConversation(
            title: "重启恢复",
            messages: [
                DesktopMessage(role: .user, text: "问题A"),
                streamingA,
                DesktopMessage(role: .user, text: "问题B"),
                streamingB,
            ]
        )
        let defaults = UserDefaults(suiteName: "amber.agent-relaunch.\(UUID().uuidString)")!
        let settings = DesktopSettings(defaults: defaults, credentials: DesktopMemoryCredentials())
        let storage = DesktopMemoryConversationStorage([stored])
        let workspace = DesktopWorkspace(settings: settings, storage: storage, provider: Provider())
        await workspace.waitUntilLoaded()
        _ = await workspace.flush()

        let recovered = try XCTUnwrap(workspace.selectedConversation)
        XCTAssertEqual(recovered.messages.map(\.state), [.complete, .cancelled, .complete, .cancelled])
        let persisted = try XCTUnwrap(storage.values.first)
        XCTAssertEqual(persisted.messages.map(\.state), [.complete, .cancelled, .complete, .cancelled])
    }
}

extension RuntimeAgentTranscriptTests {
    func testToolTranscriptPreservesBackgroundThroughFallbackAndFreezesOnlyClosedBlocks() throws {
        let conversation = DesktopConversation()
        let (workspace, provider, _) = try setup(conversation)
        workspace.draft = "查一下"
        workspace.send()
        defer { workspace.stop() }
        let tool = DesktopToolCall(id: "t", name: "history_search", output: "ok")
        let ack = DesktopMessage(id: provider.responseIDs[0], role: .assistant, text: "我来查。", tools: [tool],
                                 parts: [.text("我来查。"), .tool(tool)])
        var tail = DesktopMessage(role: .assistant, text: "", state: .streaming)
        let background = DesktopMessage(role: .assistant, text: "后台提醒", variantIDs: [UUID()])
        // Lost placeholder, intact prefix. Recover the slot ahead of the unrelated suffix.
        workspace.conversations[0].messages.removeLast()
        workspace.conversations[0].messages.append(background)
        workspace.apply([.transcript([ack, tail])], for: conversation.id)
        XCTAssertEqual(Array(workspace.conversations[0].messages.suffix(3)), [ack, tail, background])
        let other = DesktopMessage(role: .assistant, text: "异步状态")
        workspace.conversations[0].messages.insert(other, at: 2)
        tail.text = "还没写完"
        workspace.apply([.transcript([ack, tail])], for: conversation.id)
        XCTAssertEqual(Array(workspace.conversations[0].messages.suffix(4)), [ack, tail, other, background])

        func bubbles(_ turns: [DesktopMessage], hidden: Bool) throws -> [String] {
            let row = try XCTUnwrap(DesktopTranscriptTurnGrouping.projectRows(messages: turns, hidesToolCalls: hidden).first?.element)
            let blocks = row.orderedDisplayBlocks(streaming: true)
            return blocks.enumerated().flatMap { i, block -> [String] in
                guard case .text(let text) = block else { return [] }
                let open = DesktopSegmentedMarkdownCommitPolicy.isOpenTextBlock(in: row, blockIndex: i, totalBlockCount: blocks.count)
                return DesktopFinalBubbles.visible(text, streaming: open)
            }
        }
        var waiting = ack
        waiting.state = .streaming
        for hidden in [false, true] {
            XCTAssertEqual(try bubbles([waiting], hidden: hidden), ["我来查。"])
            XCTAssertEqual(try bubbles([ack, .init(role: .assistant, text: "", state: .streaming)], hidden: hidden), ["我来查。"])
            XCTAssertEqual(try bubbles([ack, tail], hidden: hidden), ["我来查。"])
        }
    }

    func testQuoteAndSegmentedTerminalStayWithRunWhenBackgroundAppends() async throws {
        let original = DesktopConversation(messages: [.init(role: .assistant, text: "旧答复")])
        let (workspace, provider, storage) = try setup(original, subagentsEnabled: true)
        workspace.draft = "请引用"
        workspace.send()
        let context = try XCTUnwrap(provider.contexts.first ?? nil)
        XCTAssertTrue(context.canUseReplyTools)
        let tools = try XCTUnwrap(context.replyTools)
        XCTAssertTrue(tools.quote("2"))
        XCTAssertFalse(tools.quote("1"))
        XCTAssertFalse(tools.quote("0"))
        let background = DesktopMessage(role: .assistant, text: "后台提醒")
        workspace.conversations[0].messages.append(background)
        let id = provider.responseIDs[0]
        workspace.apply([.snapshot(text: "一段\n\n下一段", reasoning: "")], for: original.id)
        XCTAssertEqual(workspace.conversations[0].messages.last, background)
        workspace.apply([.snapshot(text: "一段\n\n下一段结束", reasoning: ""), .complete], for: original.id)
        _ = await workspace.flush()
        let reply = try XCTUnwrap(storage.values.first?.messages.first { $0.id == id })
        XCTAssertEqual(reply.text, "一段\n\n下一段结束")
        XCTAssertEqual(reply.replyTo?.preview, "旧答复")
        XCTAssertEqual(reply.state, .complete)
        XCTAssertFalse(tools.quote("2"))
        XCTAssertEqual(storage.values.first?.messages.last, background)
        XCTAssertFalse(DesktopRunContext(conversationID: original.id, toolsEnabled: true,
                                        isSpecialistBot: true, replyTools: tools).canUseReplyTools)
        for tool in DesktopReplyTools.declarations {
            XCTAssertTrue(DesktopSubagentToolPolicy.deniedToolNames.contains(tool.name))
            XCTAssertFalse(DesktopToolRegistry.declarations.contains { $0.name == tool.name })
        }
    }

    func testVoiceSurvivesStorageAndReachesCompactionOnlyAsTranscript() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let storage = DesktopKMPConversationStorage(directory: root)
        let id = UUID()
        let json = #"{"id":"\#(id.uuidString.lowercased())","role":"assistant","parts":[{"type":"audio","url":"file:///tmp/speech.mp3","fileName":"speech.mp3","mime":"audio/mpeg","metadata":{"kind":"voice_message","durationSeconds":8,"transcript":"周三开会"}}]}"#
        let voice = DesktopMessage(id: id, role: .assistant, text: "", canonicalJSON: json)
        let conversation = DesktopConversation(messages: [
            .init(role: .user, text: "安排"), voice, .init(role: .user, text: "接着聊"),
            .init(role: .assistant, text: "好"), .init(role: .user, text: "继续"), .init(role: .assistant, text: "嗯")
        ])
        _ = try await storage.save(conversation)
        let loaded = try await storage.load(conversation.id)
        let current = try XCTUnwrap(loaded)
        XCTAssertEqual(current.messages[1].orderedContentParts.first?.audio?.voice?.transcript, "周三开会")
        let (workspace, provider, _) = try setup(current)
        workspace.requestInsight(.compact)
        for _ in 0..<100 where provider.runs.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        defer { workspace.insights.cancelAll() }
        let input = try XCTUnwrap(provider.messages.first?.first { $0.id == id })
        XCTAssertEqual(input.text, "[语音消息 8s] 周三开会")
        XCTAssertTrue(input.audios.isEmpty)
        XCTAssertFalse(input.canonicalJSON?.contains("speech.mp3") ?? true)
    }

    func testQuoteDiscardAndPartialTextOnFailureOrCancel() throws {
        for terminal in [DesktopProviderEvent.cancelled, .failed("interrupted")] {
            let original = DesktopConversation()
            let (workspace, provider, _) = try setup(original)
            workspace.draft = "消息"
            workspace.send()
            let tools = try XCTUnwrap(provider.contexts[0]?.replyTools)
            XCTAssertTrue(tools.quote("1"))
            workspace.apply([.snapshot(text: "已收到部分", reasoning: ""), terminal], for: original.id)
            let last = try XCTUnwrap(workspace.conversations.first?.messages.last)
            XCTAssertNil(last.replyTo)
            XCTAssertFalse(tools.quote("1"))
            XCTAssertEqual(last.text, "已收到部分")
            XCTAssertTrue(last.state == .failed || last.state == .cancelled)
        }
    }

    func testFinalBubbleGateAndEmojiClusters() {
        let first = "第一段\n\n## 小标题\n\n正文\n\u{60}\u{60}\u{60}\n<amber-split/>\n\u{60}\u{60}\u{60}\n$$\n<amber-split/>\n$$"
        XCTAssertEqual(DesktopFinalBubbles.visible(first, streaming: true), [])
        for tail in ["", "下一", "下一条\n\n正文", "## 标题"] {
            XCTAssertEqual(DesktopFinalBubbles.visible(first + "\n<amber-split/>\n" + tail, streaming: true), [first])
        }
        XCTAssertEqual(DesktopFinalBubbles.visible("A<amber-split/>## 标题", streaming: false), ["A", "## 标题"])
        XCTAssertEqual(DesktopFinalBubbles.visible("A<amber-split/>B", streaming: false), ["A", "B"])
        for emoji in ["🥟", "🎂", "👨‍👩‍👧", "❤️‍🔥", "👍🏽", "🇨🇳", "1️⃣"] {
            XCTAssertTrue(DesktopMessageReactionConstants.isAgentEmoji(emoji), emoji)
        }
        for invalid in ["", "字", "a", "1", "🇨", "🏽", "🥟🎂", "👍‍"] {
            XCTAssertFalse(DesktopMessageReactionConstants.isAgentEmoji(invalid), invalid)
        }
    }
}
