import XCTest
@preconcurrency import Shared
@testable import AmberMac

@MainActor final class DesktopWorkspaceContextTests: XCTestCase {
    private final class Provider: DesktopTextProvider {
        var runs: [DesktopGeneration] = []
        var requests: [[DesktopMessage]] = []
        func start(configuration: DesktopProviderConfiguration, apiKey: String,
            messages: [DesktopMessage], responseID: UUID) throws -> DesktopGeneration {
            requests.append(messages)
            let run = DesktopGeneration()
            runs.append(run)
            return run
        }
    }

    private func settings(window: Int? = nil) throws -> DesktopSettings {
        let settings = DesktopSettings(defaults: UserDefaults(suiteName: "amber.context.\(UUID().uuidString)")!,
            credentials: DesktopMemoryCredentials())
        var config = try XCTUnwrap(settings.selectedProvider)
        var model = DesktopModelConfiguration(modelID: "context-model")
        model.contextWindowTokens = window
        config.models = [model]
        config.selectedModelID = model.id
        try settings.saveProvider(config, apiKey: "test-key")
        return settings
    }

    private func temporary() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("amber-context-" + UUID().uuidString)
    }

    private func workspace(_ settings: DesktopSettings, conversation: DesktopConversation,
        provider: Provider, knowledge: DesktopKnowledgeStore? = nil) -> DesktopWorkspace {
        DesktopWorkspace(settings: settings, storage: DesktopMemoryConversationStorage([conversation]),
            provider: provider, initialConversations: [conversation], knowledge: knowledge)
    }

    private func waitForRequest(_ provider: Provider, count: Int) async throws -> [DesktopMessage] {
        let deadline = Date().addingTimeInterval(2)
        while provider.requests.count < count, Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        return try XCTUnwrap(provider.requests.last)
    }

    func testNewTopicKeepsHistoryButCutsBothRenderersAndSurvivesReload() async throws {
        let settings = try settings()
        let old = DesktopMessage(role: .user, text: "old-topic-929")
        let original = DesktopConversation(messages: [old, .init(role: .assistant, text: "old-answer-929")])
        let workspace = workspace(settings, conversation: original, provider: Provider())
        await workspace.insights.waitUntilLoaded(original.id)
        workspace.startNewTopic()
        XCTAssertTrue(workspace.insights.prepare(messages: original.messages, conversationID: original.id).isEmpty)
        await workspace.insights.waitUntilIdle(original.id)
        XCTAssertFalse(workspace.canStartNewTopic)
        XCTAssertEqual(workspace.selectedConversation?.messages, original.messages)
        let handoff = await workspace.recentCrossDeviceContextMessages(for: original.id.uuidString)
        XCTAssertTrue(handoff.isEmpty)
        XCTAssertNil(workspace.buildPassiveCheckpointRequest(for: original))
        let next = DesktopMessage(role: .user, text: "next-topic-303", createdAt: Date())
        let history = original.messages + [next]
        for version in [DesktopPromptRendererVersion.v1, .v2] {
            let request = try workspace.requestMessages(history, conversationID: original.id,
                configuration: XCTUnwrap(settings.selectedProvider), rendererVersion: version)
            let body = request.map(\.text).joined()
            XCTAssertTrue(body.contains(next.text))
            XCTAssertFalse(body.contains(old.text) || body.contains("old-answer-929"))
        }
        let backup = try await workspace.insights.backupRecord(original.id)
        let restored = DesktopConversationInsights()
        try await restored.restoreRecord(XCTUnwrap(backup), for: original.id)
        XCTAssertEqual(restored.prepare(messages: history, conversationID: original.id).map(\.id), [next.id])
        XCTAssertEqual(history.ordinaryChat.map(\.id), history.map(\.id))
    }

    func testTopicHandlesSkewedClockVariantsAndUnloadedPrefix() async throws {
        let settings = try settings()
        var config = try XCTUnwrap(settings.selectedProvider)
        config.models[0].supportsVision = false
        try settings.saveProvider(config, apiKey: "test-key")
        let image = DesktopMessage(role: .user, text: "old", images: [.init(url: "local.png")])
        let tail = DesktopMessage(role: .assistant, text: "old answer", canonicalJSON: #"{"usage":{"promptTokens":90}}"#,
                                  createdAt: Date().addingTimeInterval(1800))
        let original = DesktopConversation(messages: [image, tail])
        let workspace = workspace(settings, conversation: original, provider: Provider())
        let insights = workspace.insights
        await insights.waitUntilLoaded(original.id)
        XCTAssertThrowsError(try workspace.requestConfiguration())
        let previous = try XCTUnwrap(workspace.contextPresentationKey)
        XCTAssertEqual(workspace.contextPresentation(for: previous)?.usage?.promptTokens, 90)
        workspace.startNewTopic()
        XCTAssertTrue(insights.topicEnds(original.id).contains(tail.id))
        XCTAssertTrue(insights.needsPrefixIDs(original.id))
        await insights.waitUntilIdle(original.id)
        XCTAssertNoThrow(try workspace.requestConfiguration())
        let key = try XCTUnwrap(workspace.contextPresentationKey)
        XCTAssertNil(workspace.contextPresentation(for: key)?.usage)
        let slow = DesktopMessage(role: .user, text: "new-slow-clock", createdAt: Date().addingTimeInterval(-600))
        var variant = DesktopMessage(role: .assistant, text: "alternate")
        variant.variantIDs = [tail.id, variant.id]
        let history = [image, variant, slow]
        XCTAssertEqual(insights.prepare(messages: history, conversationID: original.id).map(\.id), [slow.id])
        let request = try workspace.requestMessages(history, conversationID: original.id, configuration: config)
        XCTAssertTrue(request.contains { $0.text.contains(slow.text) })
        insights.unloadedPrefixIDs[original.id] = [image.id]
        XCTAssertTrue(insights.topicPrefix(original.id).isEmpty)
        insights.unloadedPrefixIDs[original.id] = [image.id, tail.id, variant.id]
        XCTAssertEqual(Array(insights.topicPrefix(original.id)), [variant.id])
        XCTAssertEqual(insights.prepare(messages: [slow], conversationID: original.id).map(\.id), [slow.id])
    }

    func testQuoteReachesCanonicalProviderInputWithoutChangingSavedMessage() throws {
        let settings = try settings()
        let provider = DesktopKMPProvider()
        let anchor = DesktopMessage(role: .assistant, text: "引用的原句")
        var input = try provider.userMessage(id: UUID(), text: "请继续", attachments: [])
        let conversation = DesktopConversation(messages: [anchor, input])
        let ref = anchor.resolvedOrigin(in: conversation.id)
        input.replyTo = DesktopReplyTo(conversationId: ref.conversationId, originLedgerId: ref.originLedgerId,
                                       eventId: ref.eventId, role: "assistant", preview: anchor.text)
        let workspace = workspace(settings, conversation: conversation, provider: Provider())
        let request = try workspace.requestMessages([anchor, input], conversationID: conversation.id,
                                                    configuration: XCTUnwrap(settings.selectedProvider))
        let bridge = DesktopProviderBridge.shared
        let actual = try bridge.messages(json: DesktopJSON.encode(request))
        let projected = try DesktopJSON.decode([DesktopMessage].self, from: bridge.projectMessages(messages: actual))
        XCTAssertTrue(try XCTUnwrap(projected.last?.text).contains(anchor.text))
        XCTAssertEqual(input.text, "请继续")
        XCTAssertFalse(try XCTUnwrap(input.canonicalJSON).contains(anchor.text))
    }

    func testReactionCanBeSetAgainAfterWithdrawalAndPreservesOtherActor() async throws {
        let agent = DesktopMessageReactionState(emoji: "🫶", seq: 7, sourceLedgerId: "cloud-main")
        let row = DesktopMessage(role: .assistant, text: "完成", reactions: ["agent": agent])
        let conversation = DesktopConversation(messages: [row])
        let workspace = workspace(try settings(), conversation: conversation, provider: Provider())
        for emoji in ["👍", "👍", "❤️"] {
            workspace.toggleUserReaction(emoji: emoji, on: row.id, in: conversation.id)
        }
        await workspace.persistence?.value
        let reopened = try await workspace.storage.load(conversation.id)
        let saved = try XCTUnwrap(reopened?.messages.first)
        XCTAssertEqual(saved.reactions["user"]?.emoji, "❤️")
        XCTAssertEqual(saved.reactions["user"]?.seq, 3)
        XCTAssertEqual(saved.reactions["agent"], agent)
    }

    private func filler(_ tokens: Int) -> String { String(repeating: "a", count: tokens * 4) }

    /// Recalled memories change with the user's wording, so they must not enter the cached system prefix.
    func testRecalledMemoryIsSentBeforeTheNewestUserTurnInsteadOfInsideTheSystemPrefix() async throws {
        let settings = try settings()
        settings.systemPrompt = "始终使用中文。"
        let knowledgeDirectory = temporary()
        defer { try? FileManager.default.removeItem(at: knowledgeDirectory) }
        let knowledge = DesktopKnowledgeStore(directory: knowledgeDirectory)
        _ = try knowledge.saveMemory(DesktopMemoryRecord(content: "用户每天喝拿铁咖啡。"))

        let conversation = DesktopConversation(messages: [
            DesktopMessage(role: .user, text: "咖啡偏好"),
            DesktopMessage(role: .assistant, text: "记住了")
        ])
        let provider = Provider()
        let workspace = workspace(settings, conversation: conversation, provider: provider, knowledge: knowledge)

        workspace.draft = "再想想咖啡的事"
        workspace.send()
        let first = try await waitForRequest(provider, count: 1)

        let system = try XCTUnwrap(first.first)
        XCTAssertEqual(system.role, .system)
        XCTAssertTrue(system.text.contains("始终使用中文。"))
        XCTAssertFalse(system.text.contains("memory-context"), "recall must not enter the turn-invariant prefix")

        let lastUser = try XCTUnwrap(first.lastIndex(where: { $0.role == .user }))
        XCTAssertEqual(lastUser, first.count - 1)
        XCTAssertEqual(first[lastUser - 1].role, .assistant, "v2 folds recall into the triggering user turn with zero consecutive user roles")
        XCTAssertTrue(first[lastUser].text.contains("memory-context"))
        XCTAssertTrue(first[lastUser].text.contains("拿铁"))
        XCTAssertTrue(first[lastUser].text.hasSuffix("再想想咖啡的事"))
        XCTAssertEqual(first[lastUser].parts.last?.text, "再想想咖啡的事")

        // A second turn with unrelated wording keeps the system prefix byte-identical.
        provider.runs[0].yield(.snapshot(text: "好的", reasoning: ""))
        provider.runs[0].yield(.complete)
        _ = await workspace.flush()
        workspace.draft = "今天下雨吗"
        workspace.send()
        let second = try await waitForRequest(provider, count: 2)
        XCTAssertEqual(try XCTUnwrap(second.first).text, system.text)
        XCTAssertFalse(try XCTUnwrap(second.last(where: { $0.role == .user })).text.contains("拿铁"))
        workspace.stop()
        _ = await workspace.flush()
    }

    /// M2.3: the cache flag is opt-in, survives the settings round trip, and is off for an older record.
    func testPromptCachingFlagIsOptInAndPersists() throws {
        let settings = try settings()
        XCTAssertFalse(try XCTUnwrap(settings.selectedProvider).promptCaching)
        var config = try XCTUnwrap(settings.selectedProvider)
        config.kind = .claude
        config.baseURL = "https://api.anthropic.com/v1"
        config.promptCaching = true
        try settings.saveProvider(config, apiKey: "test-key")
        XCTAssertTrue(try XCTUnwrap(settings.selectedProvider).promptCaching)
        let legacy = #"{"id":"\#(UUID().uuidString)","name":"Old","kind":"claude","baseURL":"https://api.anthropic.com/v1","models":[{"id":"\#(UUID().uuidString)","modelID":"claude-sonnet-4","enabled":true}],"authMode":"apiKey","modelID":"claude-sonnet-4"}"#
        let decoded = try DesktopJSON.decode(DesktopProviderConfiguration.self, from: legacy)
        XCTAssertFalse(decoded.promptCaching, "older records default to no cache writes")
    }

    func testOverBudgetRequestsDropOldestTurnsAtUserBoundariesAndExplainTheTrim() async throws {
        let settings = try settings(window: 6_000)
        // Exercise a history that fits after one cut. The optional task-ui schema alone exceeds this model's prompt budget.
        settings.intelligentUIEnabled = false
        settings.systemPrompt = "始终使用中文。"
        let call = DesktopToolCall(id: "tool-1", name: "shell", status: .complete)
        let conversation = DesktopConversation(messages: [
            DesktopMessage(role: .user, text: filler(4_000)),
            DesktopMessage(role: .assistant, text: filler(4_000)),
            DesktopMessage(role: .user, text: "运行命令"),
            DesktopMessage(role: .assistant, text: "", tools: [call]),
            DesktopMessage(role: .tool, text: "done"),
            DesktopMessage(role: .assistant, text: "已完成")
        ])
        let provider = Provider()
        let workspace = workspace(settings, conversation: conversation, provider: provider)

        workspace.draft = "继续"
        workspace.send()
        let request = try await waitForRequest(provider, count: 1)

        XCTAssertEqual(request.first?.role, .system, "the system prefix survives trimming")
        XCTAssertTrue(request[0].text.contains("始终使用中文。"))
        XCTAssertEqual(request[1].role, .user, "trimming starts on a user turn right after the prefix")
        XCTAssertTrue(request.contains(where: { $0.role == .tool }))
        for (index, message) in request.enumerated() where message.role == .tool {
            XCTAssertEqual(request[index - 1].role, .assistant)
            XCTAssertFalse(request[index - 1].tools.isEmpty, "a tool result never loses its call")
        }
        let notice = try XCTUnwrap(workspace.contextNotices[conversation.id])
        XCTAssertTrue(notice.contains("省略最早的 2 条消息"))
        // The stored transcript only gains this turn (user + reply placeholder); trimming is request-only.
        XCTAssertEqual(workspace.selectedConversation?.messages.count, conversation.messages.count + 2)
        workspace.stop()
        _ = await workspace.flush()
    }

    /// M1: once a summary covers the early turns, the same stored history must not trigger another full
    /// summary on every finished turn; only new pressure past the covered boundary does.
    func testAutoCompactionDoesNotRepeatWhileCoverageIsUnchanged() async throws {
        let settings = try settings(window: 4_000)
        let conversation = DesktopConversation(messages: [
            DesktopMessage(role: .user, text: filler(3_000)),
            DesktopMessage(role: .assistant, text: filler(1_000)),
            DesktopMessage(role: .user, text: "第二问"),
            DesktopMessage(role: .assistant, text: "第二答"),
            DesktopMessage(role: .user, text: "第三问"),
            DesktopMessage(role: .assistant, text: "第三答")
        ])
        let provider = Provider()
        let workspace = workspace(settings, conversation: conversation, provider: provider)

        workspace.draft = "继续"
        workspace.send()
        provider.runs[0].yield(.snapshot(text: "回复", reasoning: ""))
        provider.runs[0].yield(.complete)
        _ = try await waitForRequest(provider, count: 2)
        provider.runs[1].yield(.snapshot(text: "目标与已确认事实。", reasoning: ""))
        provider.runs[1].yield(.complete)
        let owner = try XCTUnwrap(workspace.selectedConversation)
        await workspace.insights.waitUntilIdle(owner.id)
        XCTAssertNotNil(workspace.insights.value(.compact, for: owner))

        // One more completed turn on the same (now covered) history must not summarise again.
        workspace.draft = "再继续"
        workspace.send()
        provider.runs[2].yield(.snapshot(text: "好的", reasoning: ""))
        provider.runs[2].yield(.complete)
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(provider.requests.count, 3, "chat, one compaction, one chat — no second summary")
        _ = await workspace.flush()
    }

    /// S4: a stopped or failed turn leaves a history a summary should not bake in, so it never triggers one.
    func testStoppedTurnDoesNotTriggerAutomaticCompaction() async throws {
        let settings = try settings(window: 4_000)
        let conversation = DesktopConversation(messages: [
            DesktopMessage(role: .user, text: filler(3_000)),
            DesktopMessage(role: .assistant, text: filler(1_000)),
            DesktopMessage(role: .user, text: "第二问"),
            DesktopMessage(role: .assistant, text: "第二答"),
            DesktopMessage(role: .user, text: "第三问"),
            DesktopMessage(role: .assistant, text: "第三答")
        ])
        let provider = Provider()
        let workspace = workspace(settings, conversation: conversation, provider: provider)

        workspace.draft = "继续"
        workspace.send()
        provider.runs[0].yield(.snapshot(text: "半截回复", reasoning: ""))
        workspace.stop()
        _ = await workspace.flush()
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(provider.requests.count, 1, "only the chat request; a stopped turn does not compact")
        XCTAssertNil(workspace.insights.value(.compact, for: try XCTUnwrap(workspace.selectedConversation)))
    }

    func testNearWindowTurnsCompactAutomaticallyAfterTheTurnEnds() async throws {
        let settings = try settings(window: 4_000)
        let conversation = DesktopConversation(messages: [
            DesktopMessage(role: .user, text: filler(3_000)),
            DesktopMessage(role: .assistant, text: filler(1_000)),
            DesktopMessage(role: .user, text: "第二问"),
            DesktopMessage(role: .assistant, text: "第二答"),
            DesktopMessage(role: .user, text: "第三问"),
            DesktopMessage(role: .assistant, text: "第三答")
        ])
        let provider = Provider()
        let workspace = workspace(settings, conversation: conversation, provider: provider)

        workspace.draft = "继续"
        workspace.send()
        let chat = try XCTUnwrap(provider.runs.first)
        chat.yield(.snapshot(text: "回复", reasoning: ""))
        chat.yield(.complete)

        let compactionRequest = try await waitForRequest(provider, count: 2)
        XCTAssertEqual(compactionRequest.first?.role, .system)
        XCTAssertEqual(provider.runs.count, 2)
        XCTAssertGreaterThan(compactionRequest.count, 1, "the summary request carries the folded prefix")

        provider.runs[1].yield(.snapshot(text: "目标与已确认事实。", reasoning: ""))
        provider.runs[1].yield(.complete)
        let owner = try XCTUnwrap(workspace.selectedConversation)
        await workspace.insights.waitUntilIdle(owner.id)
        let compact = try XCTUnwrap(workspace.insights.value(.compact, for: owner))
        XCTAssertEqual(compact.sourceMessageIDs.count, 4, "the summary folds everything before the last two turns")
        XCTAssertEqual(workspace.selectedConversation?.messages.count, conversation.messages.count + 2,
                       "automatic compaction never rewrites the stored transcript")
        _ = await workspace.flush()
    }
}
