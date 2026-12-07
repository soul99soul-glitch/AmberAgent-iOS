import XCTest
import Observation
@preconcurrency import Shared
@testable import iosApp

@MainActor
final class PerfOpt3PromptRuntimeCachesTests: IOSChatKernelRunHostTestCase {

    // MARK: - 1. Static Tool Declaration Cache & Config Invalidation

    func testStaticToolDeclarationCacheHitsAndInvalidatesOnConfigChange() throws {
        ChatStaticToolDeclarationCache.shared.resetForTesting()
        defer { ChatStaticToolDeclarationCache.shared.resetForTesting() }

        let suiteName = "opt3-tool-cache-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settingsStore = SettingsStore(userDefaults: defaults, storageKey: "opt3-tool-cache-settings")
        let sharedSettings = IOSSharedSettingsStore(userDefaults: defaults)
        let viewModel = ChatViewModel(
            settingsStore: settingsStore,
            sharedSettings: sharedSettings,
            autoGenerateResponses: false
        )
        let runState = ChatConversationRunState(conversationId: nil)
        runState.messages = [UIMessage.companion.user(prompt: "你好")]

        _ = viewModel.makeTextGenerationParams(includePhoneControlTools: false, state: runState)
        let firstBridge = try XCTUnwrap(runState.toolExposureBridge)
        XCTAssertEqual(ChatStaticToolDeclarationCache.shared.buildCountForTesting, 1)

        // Second turn with unchanged config must hit cache while still creating a fresh exposure bridge.
        _ = viewModel.makeTextGenerationParams(includePhoneControlTools: false, state: runState)
        let secondBridge = try XCTUnwrap(runState.toolExposureBridge)
        XCTAssertEqual(ChatStaticToolDeclarationCache.shared.buildCountForTesting, 1)
        XCTAssertTrue(firstBridge !== secondBridge, "Each turn must allocate a fresh per-run IosToolExposureBridge")

        // Config change (execJavaScriptEnabled toggle) must invalidate cache and update declarations.
        settingsStore.execJavaScriptEnabled.toggle()
        _ = viewModel.makeTextGenerationParams(includePhoneControlTools: false, state: runState)
        XCTAssertEqual(ChatStaticToolDeclarationCache.shared.buildCountForTesting, 2)
        let afterExecToggle = Set(runState.toolExposureBridge?.fullToolDeclarations().map(\.name) ?? [])
        XCTAssertEqual(afterExecToggle.contains("exec"), settingsStore.execJavaScriptEnabled)

        // Excluded tools change produces a separate cache entry and omits excluded tools.
        _ = viewModel.makeTextGenerationParams(
            includePhoneControlTools: false,
            state: runState,
            excludedToolNames: ["ask_user"]
        )
        XCTAssertEqual(ChatStaticToolDeclarationCache.shared.buildCountForTesting, 3)
        let afterExclusion = Set(runState.toolExposureBridge?.fullToolDeclarations().map(\.name) ?? [])
        XCTAssertFalse(afterExclusion.contains("ask_user"))

        // Returning to original config hits LRU entry with 0 extra builds.
        settingsStore.execJavaScriptEnabled.toggle()
        _ = viewModel.makeTextGenerationParams(includePhoneControlTools: false, state: runState)
        XCTAssertEqual(ChatStaticToolDeclarationCache.shared.buildCountForTesting, 3)
    }

    // MARK: - 2. Upload Preparation Deduplication & Fallback Path

    func testUploadPreparationReusesFirstPassOnNormalPathAndFallsBackOnJevRecallOverride() async throws {
        // Normal path: Jev off, no compaction -> 1 runtime injection & 1 memory recall.
        let normalHarness = makeHarness()
        normalHarness.bindings.prepareJevMemoryRecall = { _, _ in nil }
        var normalRecallCalls = 0
        normalHarness.bindings.memoryRecallResultForRun = { _ in
            normalRecallCalls += 1
            return ChatMemoryContextBuilder.RecallResult(prompt: "local-\(normalRecallCalls)", records: [])
        }
        var normalInjectionCalls = 0
        normalHarness.bindings.messagesByInjectingRuntimeContextForRun = { messages, _, _, _ in
            normalInjectionCalls += 1
            return [UIMessage.companion.system(prompt: "runtime-injected")] + messages
        }
        let normalPrep = ChatRunUploadPreparation(
            runId: "opt3-normal-reuse",
            conversationId: normalHarness.conversationId,
            settings: normalHarness.dependencies.sharedSettings.snapshot,
            toolExposureBridge: normalHarness.toolExposureBridge,
            mcpEnabled: { false },
            bindings: normalHarness.bindings,
            isCurrentRun: { true },
            onPreparedUpload: { _, _, _ in }
        )
        let normalOut = try await normalPrep.prepareUploadMessages(
            normalHarness.messages,
            provider: normalHarness.providerSetting,
            params: normalHarness.params
        )
        XCTAssertEqual(normalRecallCalls, 1)
        XCTAssertEqual(normalInjectionCalls, 1)
        XCTAssertTrue(normalOut.contains { $0.role == .system && $0.toText().contains("runtime-injected") })

        // Jev override path: recallBox returns non-nil -> Pass 2 runs with recordRuleHits == true.
        let jevHarness = makeHarness()
        jevHarness.bindings.prepareJevMemoryRecall = { _, _ in
            ChatMemoryContextBuilder.RecallResult(prompt: "jev-override", records: [])
        }
        var jevRuleHits: [Bool] = []
        var jevPrompts: [String?] = []
        jevHarness.bindings.messagesByInjectingRuntimeContextForRun = { messages, _, override, recordRuleHits in
            jevRuleHits.append(recordRuleHits)
            jevPrompts.append(override?.prompt)
            return messages
        }
        let jevPrep = ChatRunUploadPreparation(
            runId: "opt3-jev-fallback",
            conversationId: jevHarness.conversationId,
            settings: jevHarness.dependencies.sharedSettings.snapshot,
            toolExposureBridge: jevHarness.toolExposureBridge,
            mcpEnabled: { false },
            bindings: jevHarness.bindings,
            isCurrentRun: { true },
            onPreparedUpload: { _, _, _ in }
        )
        _ = try await jevPrep.prepareUploadMessages(
            jevHarness.messages,
            provider: jevHarness.providerSetting,
            params: jevHarness.params
        )
        XCTAssertEqual(jevRuleHits, [false, true])
        XCTAssertEqual(jevPrompts.last, "jev-override")
    }

    // MARK: - 3. Recent Episodes Prompt Revision Cache

    func testRecentEpisodesPromptCachesByRevisionAndInvalidatesOnSealOrBudgetChange() async throws {
        ChatEpisodeContextSupport.resetRecentEpisodesPromptCacheForTesting()
        defer { ChatEpisodeContextSupport.resetRecentEpisodesPromptCacheForTesting() }

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("opt3-episode-cache-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = ChatEpisodeStore(storage: nil, baseDirectoryURL: dir)
        let convId = UUID().uuidString.lowercased()

        // Empty episodes caches empty string without invoking formatter.
        XCTAssertEqual(ChatEpisodeContextSupport.recentEpisodesPrompt(conversationId: convId, store: store), "")
        XCTAssertEqual(ChatEpisodeContextSupport.recentEpisodesPromptFormatCountForTesting, 0)

        let m1 = UIMessage.companion.user(prompt: "第一轮讨论服务器架构扩容方案预算 5000 元")
        let m2 = UIMessage.companion.assistant(prompt: "建议先压测并控制在 5000 元以内")
        _ = store.sealCurrentEpisodeIfNeeded(
            conversationId: convId,
            messages: [m1, m2],
            reason: .manualNewTopic,
            nowMillis: 1_730_680_000_000
        )

        let p1 = ChatEpisodeContextSupport.recentEpisodesPrompt(conversationId: convId, store: store)
        XCTAssertFalse(p1.isEmpty)
        XCTAssertEqual(ChatEpisodeContextSupport.recentEpisodesPromptFormatCountForTesting, 1)

        // Repeat call at same revision hits cache.
        let p2 = ChatEpisodeContextSupport.recentEpisodesPrompt(conversationId: convId, store: store)
        XCTAssertEqual(p1, p2)
        XCTAssertEqual(ChatEpisodeContextSupport.recentEpisodesPromptFormatCountForTesting, 1)

        // Different budget uses distinct cache entry.
        let pTight = ChatEpisodeContextSupport.recentEpisodesPrompt(conversationId: convId, maxTokens: 120, store: store)
        XCTAssertEqual(ChatEpisodeContextSupport.recentEpisodesPromptFormatCountForTesting, 2)
        XCTAssertLessThanOrEqual(ChatEpisodeContextSupport.estimatedTokens(for: pTight), 120)

        // Sealing another episode bumps mutationRevision and invalidates cache.
        let m3 = UIMessage.companion.user(prompt: "第二轮讨论数据库索引迁移计划")
        let m4 = UIMessage.companion.assistant(prompt: "已确定分批创建联合索引")
        _ = store.sealCurrentEpisodeIfNeeded(
            conversationId: convId,
            messages: [m1, m2, m3, m4],
            reason: .manualNewTopic,
            nowMillis: 1_730_680_600_000
        )
        let p3 = ChatEpisodeContextSupport.recentEpisodesPrompt(conversationId: convId, store: store)
        XCTAssertNotEqual(p3, p1)
        XCTAssertTrue(p3.contains("ep_0002"))
        XCTAssertEqual(ChatEpisodeContextSupport.recentEpisodesPromptFormatCountForTesting, 3)

        // Subsequent call at new revision hits cache again.
        XCTAssertEqual(ChatEpisodeContextSupport.recentEpisodesPrompt(conversationId: convId, store: store), p3)
        XCTAssertEqual(ChatEpisodeContextSupport.recentEpisodesPromptFormatCountForTesting, 3)
    }

    // MARK: - 4. Memory Metadata Direct TextPart Construction

    func testSystemMessageWithMemoryMetadataPreservesTextAndMetadataWithoutRoundtripDecode() throws {
        let complexText = """
        <memory-context>
        - memory_id=42 [core/user] 引号"测试"与反斜杠\\路径\n第二行 🚀
        </memory-context>
        """
        let msg = ChatRuntimeContextBuilder.systemMessageWithMemoryMetadata(complexText, ids: [42, 7, 42])
        XCTAssertEqual(msg.role, MessageRole.system)
        let textPart = try XCTUnwrap(msg.parts.first as? UIMessagePart.Text)
        XCTAssertEqual(textPart.text, complexText)
        XCTAssertEqual(ChatRuntimeContextBuilder.memoryCitationIds(in: textPart), [7, 42])
        XCTAssertEqual(
            IosToolOutputJsonBridge.shared.metadataString(
                part: textPart,
                key: PromptTranscriptKt.PROMPT_SECTION_METADATA
            ),
            "memory"
        )
    }

    // MARK: - 5. Prepend Incremental Fast Paths for Summary & TaskCount Caches

    func testSummaryHistoryCachePrependFastPathMatchesFullRebuild() {
        let convId = "conv-prepend-summary"
        let emptyEpisodeDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("opt3-summary-ep-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: emptyEpisodeDir) }
        let episodeStore = ChatEpisodeStore(storage: nil, baseDirectoryURL: emptyEpisodeDir)

        // Case A: suffix already contains user messages
        let tailWindow: [UIMessage] = (0..<40).flatMap { i -> [UIMessage] in
            [
                UIMessage.companion.user(prompt: "tail-user-\(i)"),
                UIMessage.companion.assistant(prompt: "tail-assistant-\(i)")
            ]
        }
        let olderPage: [UIMessage] = (0..<60).flatMap { i -> [UIMessage] in
            [
                UIMessage.companion.user(prompt: "older-user-\(i)"),
                UIMessage.companion.assistant(prompt: "older-assistant-\(i)")
            ]
        }

        let incremental = ChatListSummaryHistoryCache()
        _ = incremental.resolve(messages: tailWindow, conversationId: convId, episodeStore: episodeStore)
        let combined = olderPage + tailWindow
        let incrementalSlice = incremental.resolve(messages: combined, conversationId: convId, episodeStore: episodeStore)
        XCTAssertEqual(incremental.prependFastPathHitsForTesting, 1)

        let fresh = ChatListSummaryHistoryCache()
        let fullSlice = fresh.resolve(messages: combined, conversationId: convId, episodeStore: episodeStore)
        XCTAssertEqual(incrementalSlice.messageIDsBox.set, fullSlice.messageIDsBox.set)
        XCTAssertEqual(incrementalSlice.messageIDsBeforeLatestUserBox.set, fullSlice.messageIDsBeforeLatestUserBox.set)
        XCTAssertEqual(incrementalSlice.userMessageCount, fullSlice.userMessageCount)
        XCTAssertEqual(incrementalSlice.lastMessageID, fullSlice.lastMessageID)
        XCTAssertEqual(incrementalSlice.lastMessageIsAssistant, fullSlice.lastMessageIsAssistant)

        // Case B: assistant-only suffix (userMessageCount == 0), then prepend slice containing users
        let assistantOnlyTail = [
            UIMessage.companion.assistant(prompt: "only-a1"),
            UIMessage.companion.assistant(prompt: "only-a2")
        ]
        let mixedPrefix = [
            UIMessage.companion.assistant(prompt: "old-a0"),
            UIMessage.companion.user(prompt: "old-u0"),
            UIMessage.companion.assistant(prompt: "old-a1")
        ]
        let incAssistantOnly = ChatListSummaryHistoryCache()
        _ = incAssistantOnly.resolve(messages: assistantOnlyTail, conversationId: convId, episodeStore: episodeStore)
        let incMixed = incAssistantOnly.resolve(
            messages: mixedPrefix + assistantOnlyTail,
            conversationId: convId,
            episodeStore: episodeStore
        )
        XCTAssertEqual(incAssistantOnly.prependFastPathHitsForTesting, 1)

        let fullMixed = ChatListSummaryHistoryCache().resolve(
            messages: mixedPrefix + assistantOnlyTail,
            conversationId: convId,
            episodeStore: episodeStore
        )
        XCTAssertEqual(incMixed.messageIDsBox.set, fullMixed.messageIDsBox.set)
        XCTAssertEqual(incMixed.messageIDsBeforeLatestUserBox.set, fullMixed.messageIDsBeforeLatestUserBox.set)
        XCTAssertEqual(incMixed.userMessageCount, fullMixed.userMessageCount)
    }

    func testTaskCountCachePrependFastPathMatchesFullRebuild() {
        func makeTool(_ id: String, outputJSON: String? = nil) -> UIMessagePart.Tool {
            let output: [UIMessagePart] = outputJSON.map { [UIMessagePart.Text(text: $0, metadata: nil)] } ?? []
            return UIMessagePart.Tool(
                toolCallId: id,
                toolName: "search_web",
                input: #"{"query":"swift"}"#,
                output: output,
                approvalState: ToolApprovalState.Auto.shared,
                streamIndex: nil,
                metadata: nil
            )
        }
        func makeAssistant(_ parts: [UIMessagePart], finished: Bool = true) -> UIMessage {
            let now = chatNowLocalDateTime()
            return UIMessage(
                id: KotlinUuid.companion.random(),
                role: MessageRole.assistant,
                parts: parts,
                annotations: [],
                createdAt: now,
                finishedAt: finished ? now : nil,
                modelId: nil,
                usage: nil,
                translation: nil
            )
        }

        let tailRunning = makeAssistant([makeTool("live-tail")], finished: false)
        let tailWindow: [UIMessage] = [
            UIMessage.companion.user(prompt: "recent"),
            makeAssistant([makeTool("tail-ok", outputJSON: #"{"ok":true,"status":"completed"}"#)]),
            tailRunning
        ]
        let olderPage: [UIMessage] = [
            UIMessage.companion.user(prompt: "old-1"),
            makeAssistant([makeTool("old-fail", outputJSON: #"{"ok":false,"error":"timeout"}"#)]),
            UIMessage.companion.user(prompt: "old-2"),
            makeAssistant([UIMessagePart.Text(text: "plain older reply", metadata: nil)]),
            makeAssistant([makeTool("old-ok", outputJSON: #"{"ok":true,"status":"completed"}"#)])
        ]

        let incremental = ChatTaskCountCache()
        _ = incremental.counts(messages: tailWindow, isGenerationActive: true)

        // Prepend older page while generation stays active.
        let combined = olderPage + tailWindow
        let incCounts1 = incremental.counts(messages: combined, isGenerationActive: true)
        let incSegments1 = incremental.taskSegments(messages: combined, isGenerationActive: true)
        XCTAssertEqual(incremental.prependFastPathHitsForTesting, 1)

        let full1 = ChatTaskCountCache()
        XCTAssertEqual(incCounts1, full1.counts(messages: combined, isGenerationActive: true))
        XCTAssertEqual(incSegments1.map(\.id), full1.taskSegments(messages: combined, isGenerationActive: true).map(\.id))

        // Second prepend while generation flips from active -> inactive on the same call.
        let evenOlder: [UIMessage] = [
            UIMessage.companion.user(prompt: "ancient"),
            makeAssistant([makeTool("ancient-fail", outputJSON: #"{"ok":false,"error":"offline"}"#)])
        ]
        let combined2 = evenOlder + combined
        let incCounts2 = incremental.counts(messages: combined2, isGenerationActive: false)
        let incSegments2 = incremental.taskSegments(messages: combined2, isGenerationActive: false)
        XCTAssertEqual(incremental.prependFastPathHitsForTesting, 2)

        let full2 = ChatTaskCountCache()
        XCTAssertEqual(incCounts2, full2.counts(messages: combined2, isGenerationActive: false))
        XCTAssertEqual(incSegments2.map(\.id), full2.taskSegments(messages: combined2, isGenerationActive: false).map(\.id))
    }

    // MARK: - 6. IOSMessageInteractionStore Async Hydration & Pre-Hydration Merge

    func testInteractionStoreAsyncHydrationPreservesDiskAndPreHydrationWritesWithoutDataLoss() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("opt3-async-interactions-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let fileURL = dir.appendingPathComponent("message-interactions-v1.json")

        // Seed disk with existing interactions via synchronous writer.
        let seedStore = IOSMessageInteractionStore(fileURL: fileURL, asyncHydration: false)
        let diskOrigin = MacGatewayMessageOriginRef(conversationId: "conv-1", originLedgerId: "local:conv-1", eventId: "disk-msg")
        let diskReply = MacGatewayCloudDialogueReplyTo(
            conversationId: "conv-1",
            originLedgerId: "local:conv-1",
            eventId: "disk-target",
            role: "user",
            preview: "磁盘历史引用"
        )
        seedStore.recordOriginAndReply(originRef: diskOrigin, replyTo: diskReply, for: "disk-msg", in: "conv-1")
        seedStore.toggleLocalUserReaction(emoji: "❤️", for: "disk-msg", in: "conv-1")
        seedStore.flushPersistenceNow()

        // Cold launch async hydration: init returns immediately without blocking main thread.
        let asyncStore = IOSMessageInteractionStore(fileURL: fileURL, asyncHydration: true)
        XCTAssertFalse(asyncStore.isHydrated)

        // Observe disk-msg slot BEFORE hydration finishes; it must notify when hydration lands.
        nonisolated(unsafe) var diskSlotNotified = false
        _ = withObservationTracking {
            asyncStore.observedMetadata(for: "disk-msg", in: "conv-1")
        } onChange: {
            diskSlotNotified = true
        }

        // Write a brand-new reaction BEFORE hydration finishes!
        asyncStore.toggleLocalUserReaction(emoji: "👍", for: "new-msg", in: "conv-1")
        XCTAssertEqual(asyncStore.metadata(for: "new-msg", in: "conv-1").reactions["user"]?.emoji, "👍")

        // Await hydration completion: both disk-msg and new-msg must coexist, and disk-msg slot notified.
        await asyncStore.awaitHydrationIfNeeded()
        XCTAssertTrue(asyncStore.isHydrated)
        XCTAssertTrue(diskSlotNotified, "Observing slot before hydration must receive targeted invalidation when disk state arrives")
        XCTAssertEqual(asyncStore.metadata(for: "disk-msg", in: "conv-1").reactions["user"]?.emoji, "❤️")
        XCTAssertEqual(asyncStore.metadata(for: "disk-msg", in: "conv-1").replyTo?.preview, "磁盘历史引用")
        XCTAssertEqual(asyncStore.metadata(for: "new-msg", in: "conv-1").reactions["user"]?.emoji, "👍")

        // Flush merged snapshot and verify fresh reload sees BOTH disk-msg and new-msg.
        asyncStore.flushPersistenceNow()
        let verified = IOSMessageInteractionStore(fileURL: fileURL, asyncHydration: false)
        XCTAssertEqual(verified.metadata(for: "disk-msg", in: "conv-1").reactions["user"]?.emoji, "❤️")
        XCTAssertEqual(verified.metadata(for: "new-msg", in: "conv-1").reactions["user"]?.emoji, "👍")

        // Pre-hydration flushPersistenceNow (simulating immediate app backgrounding right after a write)
        // must merge disk first rather than overwriting existing disk interactions.
        let bgStore = IOSMessageInteractionStore(fileURL: fileURL, asyncHydration: true)
        XCTAssertFalse(bgStore.isHydrated)
        var pendingReaction = IOSMessageInteractionMetadata()
        pendingReaction.reactions["user"] = MacGatewayMessageReactionState(
            emoji: "🎉", seq: 1, updatedAtMs: 1, sourceLedgerId: "local:conv-1"
        )
        bgStore.setMetadata(pendingReaction, for: "bg-msg", in: "conv-1")
        XCTAssertFalse(bgStore.isHydrated)
        bgStore.flushPersistenceNow()
        XCTAssertTrue(bgStore.isHydrated)

        let afterBg = IOSMessageInteractionStore(fileURL: fileURL, asyncHydration: false)
        XCTAssertEqual(afterBg.metadata(for: "disk-msg", in: "conv-1").reactions["user"]?.emoji, "❤️")
        XCTAssertEqual(afterBg.metadata(for: "new-msg", in: "conv-1").reactions["user"]?.emoji, "👍")
        XCTAssertEqual(afterBg.metadata(for: "bg-msg", in: "conv-1").reactions["user"]?.emoji, "🎉")

        let toggled = IOSMessageInteractionStore(fileURL: fileURL, asyncHydration: true)
        toggled.toggleLocalUserReaction(emoji: "❤️", for: "disk-msg", in: "conv-1")
        toggled.flushPersistenceNow()
        let afterToggle = IOSMessageInteractionStore(fileURL: fileURL, asyncHydration: false)
        XCTAssertNil(afterToggle.metadata(for: "disk-msg", in: "conv-1").reactions["user"])
        XCTAssertEqual(afterToggle.metadata(for: "disk-msg", in: "conv-1").replyTo, diskReply)
    }
}
