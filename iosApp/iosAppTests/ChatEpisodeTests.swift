import XCTest
@preconcurrency import Shared
@testable import iosApp

@MainActor
final class ChatEpisodeTests: XCTestCase {

    func testManualNewEpisodeSealingAndEmptyBoundaryIdempotency() async throws {
        try await withFixture { f in
            let vm = ChatViewModel(
                settingsStore: SettingsStore(
                    userDefaults: f.defaults,
                    storageKey: "episode-test-settings-\(UUID().uuidString)"
                ),
                sharedSettings: f.settings,
                autoGenerateResponses: false
            )
            vm.conversationStore = f.conversationStore
            vm.reloadFromStore()
            let convKey = try XCTUnwrap(vm.currentConversationId?.toHexDashString())
            defer { ChatEpisodeStore.shared.remove(conversationIds: [convKey]) }

            // Empty conversation: tapping `✦ 新话题` is a no-op (no orphan divider).
            XCTAssertFalse(vm.startNewEpisode(nowMillis: 1_700_000_000_000))
            XCTAssertTrue(ChatEpisodeStore.shared.episodes(for: convKey).isEmpty)
            XCTAssertTrue(vm.contextCompactBoundaries.isEmpty)

            // Add 2 turns of Topic A.
            let u1 = UIMessage.companion.user(prompt: "帮我核算 Santiago 临时抚养费方案，目前每月 8,508 美元。")
            let a1 = UIMessage.companion.assistant(prompt: "已记录：基础临时抚养费 8,508/月，需核对教育与医疗追加项。")
            let u2 = UIMessage.companion.user(prompt: "对方申请追加课外费，我们重点准备收入反证。")
            let a2 = UIMessage.companion.assistant(prompt: "结论：优先整理近 6 个月银行流水与税表作为反证材料。")
            vm.messages = [u1, a1, u2, a2]
            _ = await f.conversationStore.saveCurrent(messages: vm.messages)

            // First `✦ 新话题` seals Topic A into `ep_0001` and projects one lightweight divider.
            XCTAssertTrue(vm.startNewEpisode(nowMillis: 1_700_000_120_000))
            let episodes = ChatEpisodeStore.shared.episodes(for: convKey)
            XCTAssertEqual(episodes.count, 1)
            XCTAssertEqual(episodes[0].id, "ep_0001")
            XCTAssertEqual(episodes[0].turnCount, 2)
            XCTAssertEqual(episodes[0].sealReason, .manualNewTopic)
            XCTAssertEqual(episodes[0].afterMessageId, a2.id.toHexDashString())

            let episodeMarkers = vm.contextCompactBoundaries.filter(\.isEpisodeBoundary)
            XCTAssertEqual(episodeMarkers.count, 1)
            XCTAssertEqual(episodeMarkers[0].afterMessageId, a2.id.toHexDashString())
            XCTAssertEqual(episodeMarkers[0].state.customCompletedTitle, "✦ 新话题 · 前序重点已归档")
            // Continuous scroll timeline retains all historical messages.
            XCTAssertEqual(vm.messages.count, 4)

            // Immediate second tap on `✦ 新话题` while at empty boundary MUST be idempotent.
            XCTAssertFalse(vm.startNewEpisode(nowMillis: 1_700_000_125_000))
            XCTAssertEqual(ChatEpisodeStore.shared.episodes(for: convKey).count, 1)
            XCTAssertEqual(vm.contextCompactBoundaries.filter(\.isEpisodeBoundary).count, 1)
        }
    }

    func testSingleStreamConversationTitleUpdatesAcrossTurnsAndEpisodes() async throws {
        try await withFixture { f in
            var capturedTitlePrompts: [String] = []
            let auxProvider = EpisodeStubProvider { prompt in
                if prompt.contains("icon:") || prompt.contains("summarize the conversation") {
                    capturedTitlePrompts.append(prompt)
                    if prompt.contains("看鞋底这么个动作") {
                        return "看鞋底防滑出行\nicon:sparkles"
                    }
                    if prompt.contains("西湖散步") {
                        return "西湖散步带伞\nicon:map"
                    }
                    return "毒舌吐槽用户\nicon:chat"
                }
                return "建议1"
            }

            let vm = ChatViewModel(
                settingsStore: SettingsStore(
                    userDefaults: f.defaults,
                    storageKey: "episode-title-settings-\(UUID().uuidString)"
                ),
                sharedSettings: f.settings,
                autoGenerateResponses: false,
                auxiliaryTextProvider: auxProvider
            )
            vm.conversationStore = f.conversationStore
            vm.reloadFromStore()
            let convId = try XCTUnwrap(vm.currentConversationId)
            let convKey = convId.toHexDashString()
            defer { ChatEpisodeStore.shared.remove(conversationIds: [convKey]) }

            // Turn 1: initial persona / roast topic -> title becomes "毒舌吐槽用户"
            let u1 = UIMessage.companion.user(prompt: "给我来个毒舌吐槽用户的风格")
            let a1 = UIMessage.companion.assistant(prompt: "行，那我就不客气了。")
            vm.messages = [u1, a1]
            await f.conversationStore.saveCurrent(messages: vm.messages)
            vm.onGenerationCompleted(state: vm.currentRun.state)

            let deadline1 = Date().addingTimeInterval(2.0)
            while f.conversationStore.currentConversation?.title != "毒舌吐槽用户", Date() < deadline1 {
                try await Task.sleep(nanoseconds: 20_000_000)
            }
            XCTAssertEqual(f.conversationStore.currentConversation?.title, "毒舌吐槽用户")

            // Turn 2 & Turn 3 in the same single-stream conversation shift topic to checking shoe soles
            let u2 = UIMessage.companion.user(prompt: "外面刚下完雨，路面看着有点滑")
            let a2 = UIMessage.companion.assistant(prompt: "出门前先翻过来看一眼鞋底花纹深不深。")
            let u3 = UIMessage.companion.user(prompt: "我刚看了一下鞋底，前掌还有纹路")
            let a3 = UIMessage.companion.assistant(prompt: "宝宝，这就对了。看鞋底这么个动作，比听天气预报都实在，纹路清楚就行。")
            vm.messages = [u1, a1, u2, a2, u3, a3]
            await f.conversationStore.saveCurrent(messages: vm.messages)
            vm.onGenerationCompleted(state: vm.currentRun.state)

            let deadline2 = Date().addingTimeInterval(2.0)
            while f.conversationStore.currentConversation?.title != "看鞋底防滑出行", Date() < deadline2 {
                try await Task.sleep(nanoseconds: 20_000_000)
            }
            XCTAssertEqual(
                f.conversationStore.currentConversation?.title,
                "看鞋底防滑出行",
                "单流对话后续轮次话题演进后应刷新会话标题，不应永久卡在首轮的「毒舌吐槽用户」"
            )

            // Seal current episode and start a new Episode topic: archived messages must not leak into title prompt
            XCTAssertTrue(vm.startNewEpisode(nowMillis: 1_700_000_200_000))
            let u4 = UIMessage.companion.user(prompt: "周末去西湖散步带什么伞比较好？")
            let a4 = UIMessage.companion.assistant(prompt: "带一把轻便的晴雨两用折叠伞就够了。")
            vm.messages = [u1, a1, u2, a2, u3, a3, u4, a4]
            await f.conversationStore.saveCurrent(messages: vm.messages)
            vm.onGenerationCompleted(state: vm.currentRun.state)

            let deadline3 = Date().addingTimeInterval(2.0)
            while f.conversationStore.currentConversation?.title != "西湖散步带伞", Date() < deadline3 {
                try await Task.sleep(nanoseconds: 20_000_000)
            }
            XCTAssertEqual(f.conversationStore.currentConversation?.title, "西湖散步带伞")
            let latestTitlePrompt = try XCTUnwrap(capturedTitlePrompts.last)
            XCTAssertTrue(latestTitlePrompt.contains("西湖散步"))
            XCTAssertFalse(
                latestTitlePrompt.contains("看鞋底这么个动作"),
                "新 Episode 的标题生成输入不应混入已归档 Episode 的旧消息"
            )
        }
    }

    func testDelayedArchiveAnchorCannotAbsorbNewerMessages() async throws {
        try await withFixture { f in
            let key = try XCTUnwrap(f.conversationStore.currentConversation?.id).toHexDashString()
            let store = ChatEpisodeStore(storage: f.conversationStore.storage, baseDirectoryURL: f.root)
            let old = UIMessage.companion.user(prompt: "昨天")
            let answer = UIMessage.companion.assistant(prompt: "已回复")
            let today = UIMessage.companion.user(prompt: "今天")
            await f.conversationStore.saveCurrent(messages: [old, answer, today])
            await store.loadIfNeeded(conversationId: key)
            XCTAssertNotNil(store.sealCurrentEpisodeIfNeeded(conversationId: key, messages: [old, answer], reason: .manualNewTopic))
            await store.flushPendingWritesForTesting()
            await store.syncMessageSeqs(for: key)
            let delayed = [today, answer]
            XCTAssertTrue(store.timelineBoundaries(conversationId: key, messages: delayed).isEmpty)
            XCTAssertNil(store.activeBoundaryMessageId(for: key, in: delayed))
            XCTAssertEqual(store.timelineBoundaries(conversationId: key, messages: [old, answer, today]).first?.afterMessageId,
                           answer.id.toHexDashString())
            store.recordMessageTimestamp(conversationId: key, messageId: today.id.toHexDashString(), timestampMillis: 1)
            XCTAssertNil(store.evaluateAutoSealReason(conversationId: key, existingMessages: [today],
                incomingMillis: 86_400_001, exemptFromTimeSplits: false, tokenThreshold: nil))
        }
    }

    func testAutomaticThreeHourIdleGapSealsPriorEpisodeBeforeNewMessage() async throws {
        try await withFixture { f in
            let convId = try XCTUnwrap(f.conversationStore.currentConversation?.id)
            let convKey = convId.toHexDashString()
            let legacyDir = f.root.appendingPathComponent("EpisodeIdle-\(UUID().uuidString)", isDirectory: true)
            let episodeStore = ChatEpisodeStore(storage: f.conversationStore.storage, baseDirectoryURL: legacyDir)

            let u1 = UIMessage.companion.user(prompt: "早上好，看下今天 iOS 构建包体积。")
            let a1 = UIMessage.companion.assistant(prompt: "当前 IPA 体积 48.2 MB，符号表正常。")
            _ = await f.conversationStore.saveCurrent(messages: [u1, a1])

            let baseMillis: Int64 = 1_730_678_400_000 // 08:00:00 CST
            episodeStore.recordMessageTimestamp(conversationId: convKey, messageId: u1.id.toHexDashString(), timestampMillis: baseMillis)
            episodeStore.recordMessageTimestamp(conversationId: convKey, messageId: a1.id.toHexDashString(), timestampMillis: baseMillis + 60_000)

            // +2 hours (7,200s <= 10,800s): must NOT split.
            let twoHoursLater = baseMillis + 60_000 + (2 * 3_600 * 1_000)
            XCTAssertNil(
                episodeStore.sealIfIdleTimeoutExceeded(
                    conversationId: convKey,
                    existingMessages: [u1, a1],
                    incomingMessageTimestampMillis: twoHoursLater
                )
            )
            XCTAssertTrue(episodeStore.episodes(for: convKey).isEmpty)

            // +3 hours + 2 seconds (> 10,800s): MUST automatically seal `[u1, a1]` into `ep_0001`.
            let overThreeHours = baseMillis + 60_000 + Int64((ChatEpisodeConstants.idleTimeoutSeconds + 2) * 1_000)
            let sealed = try XCTUnwrap(
                episodeStore.sealIfIdleTimeoutExceeded(
                    conversationId: convKey,
                    existingMessages: [u1, a1],
                    incomingMessageTimestampMillis: overThreeHours
                )
            )
            XCTAssertEqual(sealed.id, "ep_0001")
            XCTAssertEqual(sealed.sealReason, .idleTimeout)
            XCTAssertEqual(sealed.afterMessageId, a1.id.toHexDashString())

            // SQLite persistence round-trip check.
            await episodeStore.flushPendingWritesForTesting()
            let reloadedStore = ChatEpisodeStore(storage: f.conversationStore.storage, baseDirectoryURL: legacyDir)
            await reloadedStore.loadIfNeeded(conversationId: convKey)
            let reloadedEpisodes = reloadedStore.episodes(for: convKey)
            XCTAssertEqual(reloadedEpisodes.map(\.id), ["ep_0001"])
            XCTAssertEqual(reloadedEpisodes[0].startSeq, 0)
            XCTAssertEqual(reloadedEpisodes[0].endSeq, 1_024)
            XCTAssertTrue(reloadedEpisodes[0].messageIds.isEmpty, "messageIds must not be persisted to SQLite")
            XCTAssertEqual(
                reloadedStore.resolvedTimestampMillis(for: a1, conversationId: convKey),
                baseMillis + 60_000
            )
        }
    }

    func testActiveEpisodeWindowFiltersLLMUploadMessagesWithoutDroppingTimeline() async throws {
        try await withFixture { f in
            let conversationId = try XCTUnwrap(f.conversationStore.currentConversation?.id)
            let convKey = conversationId.toHexDashString()
            defer { ChatEpisodeStore.shared.remove(conversationIds: [convKey]) }

            let oldU1 = UIMessage.companion.user(prompt: "旧话题：东京五天四晚机酒预算 12,000 元。")
            let oldA1 = UIMessage.companion.assistant(prompt: "旧回复：建议住新宿附近，机票约 3,800 元。")
            _ = ChatEpisodeStore.shared.sealCurrentEpisodeIfNeeded(
                conversationId: convKey,
                messages: [oldU1, oldA1],
                reason: .manualNewTopic,
                nowMillis: 1_730_680_000_000
            )

            // Right after sealing, occupancy of empty active window excludes archived messages.
            let emptyWindowOccupancy = IOSContextCompactionCoordinator.shared.nextTurnOccupancyTokens(
                messages: [oldU1, oldA1],
                conversationId: conversationId,
                draftText: ""
            )
            XCTAssertEqual(emptyWindowOccupancy, 0)

            // New topic message arrives in the same visual stream.
            let newU2 = UIMessage.companion.user(prompt: "新话题：帮我写一段 Swift Actor 死锁排查清单。")
            let systemMsg = UIMessage.companion.system(prompt: "System base prompt")
            let fullStream = [systemMsg, oldU1, oldA1, newU2]

            let prepared = try await IOSContextCompactionCoordinator.shared.prepareMessagesForRequest(
                uploadMessages: fullStream,
                conversationId: conversationId,
                settings: f.settings.snapshot,
                params: TextGenerationParams(
                    model: f.model, temperature: nil, topP: nil, maxTokens: nil, tools: [],
                    reasoningLevel: .off, customHeaders: [], customBody: []
                ),
                fallbackProvider: f.providerSetting
            )

            let preparedIds = prepared.map { $0.id.toHexDashString() }
            XCTAssertTrue(preparedIds.contains(systemMsg.id.toHexDashString()))
            XCTAssertTrue(preparedIds.contains(newU2.id.toHexDashString()))
            XCTAssertFalse(preparedIds.contains(oldU1.id.toHexDashString()), "Archived Episode user turn must not leak into active LLM window")
            XCTAssertFalse(preparedIds.contains(oldA1.id.toHexDashString()), "Archived Episode assistant turn must not leak into active LLM window")
        }
    }

    func testRecentEpisodesIndexCapsAtEightItemsAndThreeHundredTokensAndRecallToolWorks() async throws {
        try await withFixture { f in
            let conversationId = try XCTUnwrap(f.conversationStore.currentConversation?.id)
            let convKey = conversationId.toHexDashString()
            let tempEpisodeDir = f.root.appendingPathComponent("episodes", isDirectory: true)
            let episodeStore = ChatEpisodeStore(storage: f.conversationStore.storage, baseDirectoryURL: tempEpisodeDir)

            var allMessages: [UIMessage] = []
            for idx in 1...11 {
                let u = UIMessage.companion.user(
                    prompt: idx == 2
                        ? "讨论 Santiago 抚养费争点：临时抚养费每月 8,508 美元，如何应对追加费用？"
                        : "第 \(idx) 个话题：服务器集群扩容预算 \(idx * 1_250) 元与监控告警阈值校准方案细节。"
                )
                let a = UIMessage.companion.assistant(
                    prompt: idx == 2
                        ? "建议提交真实税表反证，控制在 8,508/月基线内，驳回非必要追加项。"
                        : "已确认第 \(idx) 批节点采用双活部署，P99 延迟目标控制在 \(100 + idx)ms 以内。"
                )
                allMessages.append(contentsOf: [u, a])
                _ = await f.conversationStore.saveCurrent(messages: allMessages)
                _ = episodeStore.sealCurrentEpisodeIfNeeded(
                    conversationId: convKey,
                    messages: allMessages,
                    reason: .manualNewTopic,
                    nowMillis: 1_730_680_000_000 + Int64(idx * 600_000)
                )
            }
            await episodeStore.flushPendingWritesForTesting()

            let allSealed = episodeStore.episodes(for: convKey)
            XCTAssertEqual(allSealed.count, 11)

            // Resident Recent Episodes Index: strictly latest 8 (`ep_0004` ... `ep_0011`) and `<= 300` tokens.
            let indexPrompt = ChatEpisodeContextSupport.recentEpisodesPrompt(
                conversationId: convKey,
                isOrchestratedChild: false,
                store: episodeStore
            )
            XCTAssertFalse(indexPrompt.contains("ep_0001"))
            XCTAssertFalse(indexPrompt.contains("ep_0003"))
            XCTAssertTrue(indexPrompt.contains("ep_0004"))
            XCTAssertTrue(indexPrompt.contains("ep_0011"))
            let tokens = ChatEpisodeContextSupport.estimatedTokens(for: indexPrompt)
            XCTAssertLessThanOrEqual(tokens, ChatEpisodeConstants.maxRecentEpisodesIndexTokens, "Index tokens (\(tokens)) exceeded 300 limit")

            // Orchestrated child worker receives empty index (strict worker isolation).
            XCTAssertEqual(
                ChatEpisodeContextSupport.recentEpisodesPrompt(
                    conversationId: convKey,
                    isOrchestratedChild: true,
                    store: episodeStore
                ),
                ""
            )

            // Resident tool exposure & approval-free contract.
            let declaration = ChatEpisodeRecallTool.declaration
            XCTAssertEqual(declaration.name, "episode_recall")
            XCTAssertFalse(declaration.needsApproval)
            XCTAssertTrue(declaration.allowsAutoApproval)
            XCTAssertFalse(declaration.mandatoryApproval)

            let vm = ChatViewModel(
                settingsStore: SettingsStore(
                    userDefaults: f.defaults,
                    storageKey: "episode-test-settings-recall-\(UUID().uuidString)"
                ),
                sharedSettings: f.settings,
                autoGenerateResponses: false
            )
            vm.conversationStore = f.conversationStore
            vm.reloadFromStore()
            XCTAssertTrue(vm.currentToolDeclarationNames().contains("episode_recall"))

            // Exact `episode_id` recall retrieves `ep_0002` even after it aged out of the 8-item index.
            let byIdRaw = await ChatEpisodeRecallTool.execute(
                arguments: #"{"episode_id":"ep_0002"}"#,
                currentConversationId: conversationId,
                conversationStore: f.conversationStore,
                episodeStore: episodeStore
            )
            let byIdObj = try XCTUnwrap(ChatToolCallParsing.jsonObject(byIdRaw))
            XCTAssertEqual(byIdObj["ok"] as? Bool, true)
            XCTAssertEqual(byIdObj["episode_id"] as? String, "ep_0002")
            let transcript = try XCTUnwrap(byIdObj["transcript"] as? String)
            XCTAssertTrue(transcript.contains("8,508"))
            XCTAssertTrue(transcript.contains("税表反证"))

            // Keyword `query` recall finds `ep_0002` by entity name.
            let byQueryRaw = await ChatEpisodeRecallTool.execute(
                arguments: #"{"query":"Santiago 8,508"}"#,
                currentConversationId: conversationId,
                conversationStore: f.conversationStore,
                episodeStore: episodeStore
            )
            let byQueryObj = try XCTUnwrap(ChatToolCallParsing.jsonObject(byQueryRaw))
            XCTAssertEqual(byQueryObj["ok"] as? Bool, true)
            XCTAssertEqual(byQueryObj["matched_episode_id"] as? String, "ep_0002")
        }
    }

    func testEpisodeDigestSurvivesMemoryRestrictionsAndPermissionChanges() async throws {
        enum Restriction: CaseIterable {
            case isolated, noWrite, noExtraction, coreOnly, changedDuringRequest, polluted, pollutedAfterSwitch
        }
        for restriction in Restriction.allCases {
            for online in [true, false] {
                try await withFixture { f in
                    let id = try XCTUnwrap(f.conversationStore.currentConversation?.id)
                    let key = id.toHexDashString()
                    if restriction == .polluted {
                        let marked = await f.conversationStore.markConversationMemoryPolluted(id)
                        XCTAssertTrue(marked)
                    }
                    let hubs = AmberHubStore.shared
                    let originalHubs = hubs.hubs
                    defer { hubs.hubs = originalHubs }
                    if restriction == .isolated {
                        hubs.hubs.append(AmberHubItem(title: "sandbox", memoryPolicy: .hubIsolated, conversationIds: [key]))
                    }
                    if restriction == .coreOnly {
                        f.settings.setMemoryRuntimeEnabled(core: true, shortTerm: false, longTerm: false)
                    }
                    f.settings.setMemoryExtractionSettings(enabled: restriction != .noExtraction)
                    let store = ChatEpisodeStore(baseDirectoryURL: f.root.appendingPathComponent("episodes"))
                    let messages = [
                        UIMessage.companion.user(prompt: "我偏好用中文整理每周项目进度。"),
                        UIMessage.companion.assistant(prompt: "好的。"),
                        UIMessage.companion.user(prompt: "检查这份配置 api_key=fixture_credential"),
                        UIMessage.companion.assistant(prompt: "收到了。")
                    ]
                    let episode = try XCTUnwrap(store.sealCurrentEpisodeIfNeeded(
                        conversationId: key, messages: messages, reason: .manualNewTopic, nowMillis: 1_730_680_000_000
                    ))
                    let provider = EpisodeStubProvider { prompt in
                        XCTAssertFalse(prompt.contains("fixture_credential"))
                        XCTAssertEqual(prompt.contains("memories"), restriction == .changedDuringRequest || restriction == .pollutedAfterSwitch)
                        if restriction == .changedDuringRequest {
                            f.settings.setMemoryExtractionSettings(enabled: false)
                        } else if restriction == .pollutedAfterSwitch {
                            await f.conversationStore.newConversation()
                            XCTAssertNotEqual(f.conversationStore.currentConversation?.id, id)
                            let marked = await f.conversationStore.markConversationMemoryPolluted(id)
                            XCTAssertTrue(marked)
                            XCTAssertEqual(f.conversationStore.allSummaries.first { $0.id == id }?.memoryMode, .polluted)
                        }
                        guard online else { return "" }
                        return #"{"title":"周报","summary":"每周进度","memories":[{"scope":"LONG_TERM","kind":"USER","content":"我偏好用中文整理每周项目进度"}]}"#
                    }
                    let distiller = ChatEpisodeDistiller(
                        episodeStore: store, memoryPersistence: f.persistence, auditStore: f.audit, textProvider: provider,
                        extraction: f.extraction(writesEnabled: { restriction != .noWrite }), defaults: f.defaults
                    )
                    let outcome = await distiller.distill(episode: episode, episodeMessages: messages, sharedSettings: f.settings)
                    XCTAssertEqual(outcome.totalMutated, 0)
                    XCTAssertTrue(f.persistence.records.isEmpty)
                    let archived = try XCTUnwrap(store.episode(id: episode.id, in: key))
                    XCTAssertFalse(archived.summary.isEmpty)
                    XCTAssertEqual(archived.distillationStatus, online ? .completedModel : .completedDeterministic)
                }
            }
        }
    }

    func testOfflineSimilarFactsNeitherReinforceOppositePreferenceNorReplaceUnrelatedMeeting() async throws {
        try await withFixture { f in
            let key = try XCTUnwrap(f.conversationStore.currentConversation?.id.toHexDashString())
            let store = ChatEpisodeStore(baseDirectoryURL: f.root.appendingPathComponent("episodes"))
            let originals = ["我喜欢每天早上喝一杯不加糖的咖啡", "我负责北京团队每周一上午9点的例会"]
            let additions = ["我不喜欢每天早上喝一杯不加糖的咖啡", "我负责上海团队每周一上午10点的例会"]
            let records = originals.map { content in
                IosMemoryFactory.shared.addDetailedMemory(
                    scope: .longTerm, kind: .user, content: content, assistantId: IosMemoryFactory.shared.LONG_TERM_MEMORY_ID,
                    sourceConversationId: nil, sourceMessageIds: [], supersedesIds: [],
                    expiresAt: nil, confidence: 1, pinned: false, archived: false
                )
            }
            XCTAssertTrue(f.persistence.persist(previousRecords: []))
            f.settings.setMemoryExtractionSettings(enabled: true)
            let messages = additions.flatMap { [UIMessage.companion.user(prompt: $0), UIMessage.companion.assistant(prompt: "好的。")] }
            let episode = try XCTUnwrap(store.sealCurrentEpisodeIfNeeded(
                conversationId: key, messages: messages, reason: .manualNewTopic, nowMillis: 1_730_680_000_000
            ))
            let distiller = ChatEpisodeDistiller(
                episodeStore: store, memoryPersistence: f.persistence, auditStore: f.audit,
                textProvider: EpisodeStubProvider { _ in "" }, extraction: f.extraction(), defaults: f.defaults
            )
            let outcome = await distiller.distill(episode: episode, episodeMessages: messages, sharedSettings: f.settings)
            XCTAssertEqual(outcome.addedCount, 2)
            XCTAssertEqual(outcome.reinforcedCount, 0)
            XCTAssertEqual(outcome.supersededCount, 0)
            for record in records {
                XCTAssertEqual(f.persistence.records.first { $0.id == record.id }, record)
            }
            XCTAssertEqual(Set(f.persistence.records.filter { !$0.archived }.map(\.content)), Set(originals + additions))
        }
    }

    func testBackgroundDistillationRequiresTwoTurnsAndDeduplicatesOrSupersedesMemories() async throws {
        try await withFixture { f in
            let tempEpisodeDir = f.root.appendingPathComponent("episodes-distill", isDirectory: true)
            let episodeStore = ChatEpisodeStore(baseDirectoryURL: tempEpisodeDir)
            let convKey = try XCTUnwrap(f.conversationStore.currentConversation?.id.toHexDashString())
            f.settings.setMemoryExtractionSettings(enabled: true)

            // Seed existing memories: one preference to be reinforced, one project metric to be superseded.
            let existingPref = IosMemoryFactory.shared.addDetailedMemory(
                scope: .longTerm, kind: .feedback,
                content: "汇报方案时偏好先给核心结论，再列简要行动项",
                assistantId: IosMemoryFactory.shared.LONG_TERM_MEMORY_ID,
                sourceConversationId: nil, sourceMessageIds: [], supersedesIds: [],
                expiresAt: nil, confidence: 1, pinned: false, archived: false
            )
            let existingMetric = IosMemoryFactory.shared.addDetailedMemory(
                scope: .longTerm, kind: .project,
                content: "Santiago 案临时抚养费暂估为每月 7,200 美元",
                assistantId: IosMemoryFactory.shared.LONG_TERM_MEMORY_ID,
                sourceConversationId: nil, sourceMessageIds: [], supersedesIds: [],
                expiresAt: nil, confidence: 1, pinned: false, archived: false
            )
            XCTAssertTrue(f.persistence.persist(previousRecords: []))

            var modelCallCount = 0
            let stubProvider = EpisodeStubProvider { _ in
                modelCallCount += 1
                return """
                {
                  "title": "Santiago 抚养费核定",
                  "summary": "临时抚养费核定 8,508 美元/月，准备近半年税表反证追加项",
                  "memories": [
                    {"scope": "LONG_TERM", "kind": "FEEDBACK", "content": "汇报方案时偏好先给核心结论，再列简要行动项"},
                    {"scope": "LONG_TERM", "kind": "PROJECT", "content": "Santiago 案临时抚养费核定为每月 8,508 美元"},
                    {"scope": "LONG_TERM", "kind": "PROJECT", "content": "正在推进 Amber iOS 单流 Episode 上下文隔离改造"}
                  ]
                }
                """
            }
            let distiller = ChatEpisodeDistiller(
                episodeStore: episodeStore,
                memoryPersistence: f.persistence,
                auditStore: f.audit,
                textProvider: stubProvider,
                extraction: f.extraction(),
                defaults: f.defaults
            )

            // 1. Short Episode (< 2 turns) skips model call & memory writes.
            let shortMessages = [
                UIMessage.companion.user(prompt: "在吗？"),
                UIMessage.companion.assistant(prompt: "在的，请说。")
            ]
            let shortEp = try XCTUnwrap(
                episodeStore.sealCurrentEpisodeIfNeeded(
                    conversationId: convKey,
                    messages: shortMessages,
                    reason: .manualNewTopic,
                    nowMillis: 1_730_680_000_000
                )
            )
            XCTAssertEqual(shortEp.turnCount, 1)
            let shortOutcome = await distiller.distill(
                episode: shortEp,
                episodeMessages: shortMessages,
                sharedSettings: f.settings
            )
            XCTAssertEqual(modelCallCount, 0)
            XCTAssertEqual(shortOutcome.totalMutated, 0)

            // 2. Substantive Episode (>= 2 turns) refines summary and deduplicates/supersedes memories.
            let substantiveMessages = [
                UIMessage.companion.user(prompt: "最新裁定出来了，Santiago 案临时抚养费定在每月 8,508 美元。"),
                UIMessage.companion.assistant(prompt: "收到，已从此前暂估的 7,200 更新为 8,508 美元/月。"),
                UIMessage.companion.user(prompt: "另外我正在推进 Amber iOS 单流 Episode 上下文隔离改造，记得结论先行。"),
                UIMessage.companion.assistant(prompt: "明白：结论先行，聚焦 Episode 隔离与防失忆目录。")
            ]
            let fullMessages = shortMessages + substantiveMessages
            let ep2 = try XCTUnwrap(
                episodeStore.sealCurrentEpisodeIfNeeded(
                    conversationId: convKey,
                    messages: fullMessages,
                    reason: .manualNewTopic,
                    nowMillis: 1_730_680_600_000
                )
            )
            XCTAssertEqual(ep2.turnCount, 2)

            let outcome = await distiller.distill(
                episode: ep2,
                episodeMessages: substantiveMessages,
                sharedSettings: f.settings,
                nowMillis: 1_730_680_610_000
            )
            XCTAssertEqual(modelCallCount, 1)
            XCTAssertEqual(outcome.reinforcedCount, 1, "Exact duplicate preference should reinforce existing record")
            XCTAssertEqual(outcome.supersededCount, 1, "Updated numeric fact should supersede outdated record")
            XCTAssertEqual(outcome.addedCount, 1, "Brand new project focus should be added once")

            let updatedEp2 = try XCTUnwrap(episodeStore.episode(id: ep2.id, in: convKey))
            XCTAssertEqual(updatedEp2.title, "Santiago 抚养费核定")
            XCTAssertTrue(updatedEp2.summary.contains("8,508"))
            XCTAssertEqual(updatedEp2.distillationStatus, .completedModel)

            let activeRecords = f.persistence.records.filter { !$0.archived && $0.kind != .topic }
            XCTAssertEqual(activeRecords.count, 3, "Must remain 3 clean active records instead of 5 bloated duplicates")
            XCTAssertTrue(activeRecords.contains { $0.id == existingPref.id })
            XCTAssertFalse(activeRecords.contains { $0.id == existingMetric.id }, "Outdated 7,200 record must be archived")
            XCTAssertTrue(activeRecords.contains { $0.content.contains("8,508") })
            XCTAssertTrue(activeRecords.contains { $0.content.contains("Episode 上下文隔离") })

            // Verify 3D Embodiment portrait cache was refreshed synchronously on persist.
            let portraitData = try XCTUnwrap(f.defaults.data(forKey: "app.amber.ios.agentSoul.memoryPortrait.v1"))
            let portrait = try JSONDecoder().decode(AgentMemoryPortraitSummary.self, from: portraitData)
            XCTAssertFalse(portrait.identityAndFocus.isEmpty)
        }
    }

    func testEmptyEpisodeBoundarySnapshotResolutionAndBodyMessageIsolation() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("EpisodeBoundarySnapshot-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = ChatEpisodeStore(baseDirectoryURL: tempDir)
        let convId = UUID().uuidString.lowercased()

        let u1 = UIMessage.companion.user(prompt: "旧话题：讨论架构方案")
        let a1 = UIMessage.companion.assistant(prompt: "已记录旧话题要点。")
        XCTAssertFalse(
            ChatView.resolvedIsAtEmptyEpisodeBoundary(
                conversationId: convId,
                messages: [u1, a1],
                episodeStore: store
            ),
            "无 Episode 的会话不应被判为空边界"
        )

        _ = store.sealCurrentEpisodeIfNeeded(
            conversationId: convId,
            messages: [u1, a1],
            reason: .manualNewTopic,
            nowMillis: 1_730_680_000_000
        )
        XCTAssertTrue(
            ChatView.resolvedIsAtEmptyEpisodeBoundary(
                conversationId: convId,
                messages: [u1, a1],
                episodeStore: store
            ),
            "刚点新话题封存后应处于空 Episode 边界，顶栏标题切回 Hub/默认名"
        )

        let u2 = UIMessage.companion.user(prompt: "新话题第一条消息")
        XCTAssertFalse(
            ChatView.resolvedIsAtEmptyEpisodeBoundary(
                conversationId: convId,
                messages: [u1, a1, u2],
                episodeStore: store
            ),
            "新话题首条消息发送后必须退出空 Episode 边界，顶栏恢复展示话题标题"
        )

        let freshConvId = UUID().uuidString.lowercased()
        XCTAssertFalse(
            ChatView.resolvedIsAtEmptyEpisodeBoundary(
                conversationId: freshConvId,
                messages: [],
                episodeStore: store
            ),
            "新建空会话不应处于空 Episode 边界"
        )

        // 静态防回归：conversationTitleForIsland 不得读取 viewModel.messages，切断 ChatView.body 订阅泄漏。
        let signalsURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("iosApp/Chat/Presentation/ChatViewScreenSignals.swift")
        let source = try String(contentsOf: signalsURL, encoding: .utf8)
        let titleRange = try XCTUnwrap(source.range(of: "var conversationTitleForIsland: String"))
        let nextDeclRange = try XCTUnwrap(source.range(of: "func compactIslandText", range: titleRange.upperBound..<source.endIndex))
        let titleBody = String(source[titleRange.lowerBound..<nextDeclRange.lowerBound])
        XCTAssertFalse(
            titleBody.contains("viewModel.messages"),
            "conversationTitleForIsland 禁止直接读取 viewModel.messages，否则有 Episode 会话在流式期间会导致 ChatView.body 每拍重算"
        )
    }

    // MARK: - Track B2: SQLite Ledger, Auto-Sealing, Seq Boundaries & Out-of-Window Recall

    func testLegacySidecarIdempotentImportToSQLiteAndRenameToImported() async throws {
        try await withFixture { f in
            let convId = try XCTUnwrap(f.conversationStore.currentConversation?.id)
            let convKey = convId.toHexDashString()
            let u1 = UIMessage.companion.user(prompt: "旧话题：准备周末登山装备清单")
            let a1 = UIMessage.companion.assistant(prompt: "建议带冲锋衣、头灯和 2L 饮水。")
            let u2 = UIMessage.companion.user(prompt: "另外记一下周一下午三点开会")
            let a2 = UIMessage.companion.assistant(prompt: "好的，已记下周一 15:00 会议。")
            _ = await f.conversationStore.saveCurrent(messages: [u1, a1, u2, a2])

            let legacyDir = f.root.appendingPathComponent("legacy-sidecars", isDirectory: true)
            try FileManager.default.createDirectory(at: legacyDir, withIntermediateDirectories: true)
            let sidecarURL = ChatEpisodeStore.fileURL(for: convKey, in: legacyDir)

            let validEpJSON: [String: Any] = [
                "id": "ep_0001",
                "conversationId": convKey,
                "ordinal": 1,
                "afterMessageId": a1.id.toHexDashString(),
                "startMessageId": u1.id.toHexDashString(),
                "endMessageId": a1.id.toHexDashString(),
                "messageIds": [u1.id.toHexDashString(), a1.id.toHexDashString()],
                "turnCount": 1,
                "startedAtMillis": 1_730_678_400_000,
                "sealedAtMillis": 1_730_678_460_000,
                "sealReason": "manual_new_topic",
                "title": "周末登山装备",
                "summary": "冲锋衣、头灯和 2L 饮水",
                "distillationStatus": "skipped_short"
            ]
            let orphanEpJSON: [String: Any] = [
                "id": "ep_0002",
                "conversationId": convKey,
                "ordinal": 2,
                "afterMessageId": UUID().uuidString.lowercased(),
                "startMessageId": UUID().uuidString.lowercased(),
                "endMessageId": UUID().uuidString.lowercased(),
                "messageIds": [UUID().uuidString.lowercased()],
                "turnCount": 1,
                "startedAtMillis": 1_730_679_000_000,
                "sealedAtMillis": 1_730_679_060_000,
                "sealReason": "idle_timeout",
                "title": "不存在的孤儿段",
                "summary": "应被丢弃",
                "distillationStatus": "skipped_short"
            ]
            let ledgerJSON: [String: Any] = [
                "version": 1,
                "conversationId": convKey,
                "nextOrdinal": 3,
                "episodes": [validEpJSON, orphanEpJSON],
                "messageTimestampsMillis": [
                    u1.id.toHexDashString(): 1_730_678_400_000,
                    a1.id.toHexDashString(): 1_730_678_460_000
                ]
            ]
            let data = try JSONSerialization.data(withJSONObject: ledgerJSON, options: [.sortedKeys])
            try data.write(to: sidecarURL, options: .atomic)

            // First load imports valid episode & timestamps, drops unmappable episode, and renames `.json` -> `.json.imported`.
            let store1 = ChatEpisodeStore(storage: f.conversationStore.storage, baseDirectoryURL: legacyDir)
            await store1.loadIfNeeded(conversationId: convKey)
            let imported = store1.episodes(for: convKey)
            XCTAssertEqual(imported.count, 1)
            XCTAssertEqual(imported[0].id, "ep_0001")
            XCTAssertEqual(imported[0].startSeq, 0)
            XCTAssertEqual(imported[0].endSeq, 1_024)
            XCTAssertFalse(imported[0].endNodeId.isEmpty)
            XCTAssertEqual(store1.resolvedTimestampMillis(for: a1, conversationId: convKey), 1_730_678_460_000)

            let importedSidecarURL = URL(fileURLWithPath: sidecarURL.path + ".imported")
            XCTAssertFalse(FileManager.default.fileExists(atPath: sidecarURL.path))
            XCTAssertTrue(FileManager.default.fileExists(atPath: importedSidecarURL.path), "Sidecar must be renamed to .imported, never deleted")

            // Second load on a brand-new store is strictly idempotent (even if another sidecar reappears).
            try data.write(to: sidecarURL, options: .atomic)
            let store2 = ChatEpisodeStore(storage: f.conversationStore.storage, baseDirectoryURL: legacyDir)
            await store2.loadIfNeeded(conversationId: convKey)
            XCTAssertEqual(store2.episodes(for: convKey).map(\.id), ["ep_0001"])
        }
    }

    func testCrossDayBoundaryAndDividerFormatting() async throws {
        try await withFixture { f in
            let vm = ChatViewModel(
                settingsStore: SettingsStore(
                    userDefaults: f.defaults,
                    storageKey: "episode-crossday-\(UUID().uuidString)"
                ),
                sharedSettings: f.settings,
                autoGenerateResponses: false
            )
            vm.conversationStore = f.conversationStore
            vm.reloadFromStore()
            let convId = try XCTUnwrap(vm.currentConversationId)
            let convKey = convId.toHexDashString()
            let episodeStore = ChatEpisodeStore(storage: f.conversationStore.storage, baseDirectoryURL: f.root.appendingPathComponent("ep-crossday"))

            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 8 * 3_600))

            func millis(_ y: Int, _ m: Int, _ d: Int, _ h: Int, _ min: Int) throws -> Int64 {
                let comps = DateComponents(calendar: calendar, timeZone: calendar.timeZone, year: y, month: m, day: d, hour: h, minute: min)
                let date = try XCTUnwrap(calendar.date(from: comps))
                return Int64(date.timeIntervalSince1970 * 1_000.0)
            }

            let u1 = UIMessage.companion.user(prompt: "睡前聊两句")
            let a1 = UIMessage.companion.assistant(prompt: "好呀，晚安前慢慢聊。")
            vm.messages = [u1, a1]
            _ = await f.conversationStore.saveCurrent(messages: vm.messages)

            // Case A: 23:50 -> next day 00:10 (20 min < 30 min): MUST NOT split.
            let t2350 = try millis(2026, 12, 7, 23, 50)
            let t0010 = try millis(2026, 12, 8, 0, 10)
            episodeStore.recordMessageTimestamp(conversationId: convKey, messageId: a1.id.toHexDashString(), timestampMillis: t2350)
            XCTAssertNil(
                vm.sealActiveEpisodeIfNeeded(
                    trigger: .userSend,
                    incomingMillis: t0010,
                    episodeStore: episodeStore,
                    calendar: calendar
                )
            )
            XCTAssertTrue(episodeStore.episodes(for: convKey).isEmpty)

            // Case B: 23:00 -> next day 08:00 (date changed & >= 30m): MUST split as `.crossDay`.
            let t2300 = try millis(2026, 12, 7, 23, 0)
            let t0800 = try millis(2026, 12, 8, 8, 0)
            episodeStore.recordMessageTimestamp(conversationId: convKey, messageId: a1.id.toHexDashString(), timestampMillis: t2300)
            let center = NotificationCenter()
            var receivedNotifications: [Notification] = []
            let token = center.addObserver(
                forName: ChatEpisodeConstants.proactiveEpisodeSealedNotificationName,
                object: nil,
                queue: nil
            ) { receivedNotifications.append($0) }
            defer { center.removeObserver(token) }

            let sealed = try XCTUnwrap(
                vm.sealActiveEpisodeIfNeeded(
                    trigger: .userSend,
                    incomingMillis: t0800,
                    episodeStore: episodeStore,
                    calendar: calendar,
                    notificationCenter: center
                )
            )
            XCTAssertEqual(sealed.sealReason, .crossDay)
            XCTAssertEqual(receivedNotifications.count, 1, "Normal non-legacyBackfill seal must post proactive notification")
            XCTAssertEqual(receivedNotifications.first?.userInfo?["episodeId"] as? String, "ep_0001")
            XCTAssertEqual(receivedNotifications.first?.userInfo?["sealReason"] as? String, "cross_day")

            // Verify lightweight date divider formatting (§3.4).
            let sameDayNow = Date(timeIntervalSince1970: Double(t0800) / 1_000.0)
            let nextWeekNow = Date(timeIntervalSince1970: Double(try millis(2026, 12, 15, 10, 0)) / 1_000.0)
            XCTAssertEqual(
                sealed.sealReason.timelineDividerTitle(sealedAtMillis: t0800, now: sameDayNow, calendar: calendar),
                "今天 08:00"
            )
            XCTAssertEqual(
                sealed.sealReason.timelineDividerTitle(sealedAtMillis: t2300, now: nextWeekNow, calendar: calendar),
                "12月7日 周一 23:00"
            )
        }
    }

    func testActiveMillionTokenConversationSurvivesNormalLimitButPressureStillSeals() async throws {
        try await withFixture(contextWindow: 1_000_000) { f in
            let vm = ChatViewModel(settingsStore: SettingsStore(userDefaults: f.defaults),
                                   sharedSettings: f.settings, autoGenerateResponses: false)
            vm.conversationStore = f.conversationStore
            vm.reloadFromStore()
            let id = try XCTUnwrap(vm.currentConversationId)
            let key = id.toHexDashString()
            let store = ChatEpisodeStore(storage: f.conversationStore.storage, baseDirectoryURL: f.root)
            let now: Int64 = 1_733_560_000_000
            let history = [UIMessage.companion.user(prompt: "继续分析"),
                           UIMessage.companion.assistant(prompt: String(repeating: "a", count: 520_000))]
            let estimate = IOSContextCompactionCoordinator.estimatedTokensForRequest(history)
            XCTAssertGreaterThan(estimate, 120_000)
            store.recordMessageTimestamp(conversationId: key, messageId: history[1].id.toHexDashString(), timestampMillis: now)
            XCTAssertNil(vm.sealActiveEpisodeIfNeeded(incomingMillis: now + 1_799_999, messages: history, episodeStore: store))
            XCTAssertTrue(store.episodes(for: key).isEmpty)

            @MainActor func reason(gap: Int64, trigger: Int?) -> ChatEpisodeSealReason? {
                store.evaluateAutoSealReason(conversationId: key, existingMessages: history,
                                             incomingMillis: now + gap, exemptFromTimeSplits: false,
                                             tokenThreshold: 120_000, compactionTrigger: trigger)
            }
            XCTAssertNil(reason(gap: 60_000, trigger: 200_000))
            XCTAssertEqual(reason(gap: 60_000, trigger: 160_000), .tokenThreshold)
            XCTAssertEqual(reason(gap: 60_000, trigger: nil), .tokenThreshold)
            XCTAssertEqual(reason(gap: 1_800_000, trigger: 850_000), .tokenThreshold)

            let medium = [UIMessage.companion.user(prompt: String(repeating: "a", count: 120_000))]
            XCTAssertGreaterThan(IOSContextCompactionCoordinator.estimatedTokensForRequest(medium), 24_000)
            store.recordMessageTimestamp(conversationId: key, messageId: medium[0].id.toHexDashString(), timestampMillis: now)
            XCTAssertNil(vm.sealActiveEpisodeIfNeeded(incomingMillis: now + 60_000, messages: medium, episodeStore: store))
            XCTAssertNil(vm.sealActiveEpisodeIfNeeded(incomingMillis: now + 1_800_000, messages: medium, episodeStore: store))
        }
    }

    func testFortyTurnThresholdAndTokenThresholdAndDedicatedExecutionLinePolicies() async throws {
        try await withFixture { f in
            let vm = ChatViewModel(
                settingsStore: SettingsStore(
                    userDefaults: f.defaults,
                    storageKey: "episode-thresholds-\(UUID().uuidString)"
                ),
                sharedSettings: f.settings,
                autoGenerateResponses: false
            )
            vm.conversationStore = f.conversationStore
            vm.reloadFromStore()
            let convId = try XCTUnwrap(vm.currentConversationId)
            let convKey = convId.toHexDashString()
            let episodeStore = ChatEpisodeStore(storage: f.conversationStore.storage, baseDirectoryURL: f.root.appendingPathComponent("ep-turns"))
            let baseMillis: Int64 = 1_733_560_000_000

            // Build 39 turns (78 messages) -> must NOT trigger turnThreshold.
            var msgs: [UIMessage] = []
            for idx in 1...39 {
                let u = UIMessage.companion.user(prompt: "第 \(idx) 轮提问")
                let a = UIMessage.companion.assistant(prompt: "第 \(idx) 轮简短回答")
                msgs.append(contentsOf: [u, a])
            }
            vm.messages = msgs
            episodeStore.recordMessageTimestamp(conversationId: convKey, messageId: msgs.last!.id.toHexDashString(), timestampMillis: baseMillis)
            XCTAssertNil(
                vm.sealActiveEpisodeIfNeeded(
                    trigger: .userSend,
                    incomingMillis: baseMillis + 60_000,
                    episodeStore: episodeStore
                )
            )

            // A 40th turn alone cannot interrupt active discussion. The normal limit applies after a pause.
            let u40 = UIMessage.companion.user(prompt: "第 40 轮提问")
            let a40 = UIMessage.companion.assistant(prompt: "第 40 轮回答")
            msgs.append(contentsOf: [u40, a40])
            vm.messages = msgs
            _ = await f.conversationStore.saveCurrent(messages: msgs)
            episodeStore.recordMessageTimestamp(conversationId: convKey, messageId: a40.id.toHexDashString(), timestampMillis: baseMillis + 120_000)

            XCTAssertNil(vm.sealActiveEpisodeIfNeeded(incomingMillis: baseMillis + 180_000, episodeStore: episodeStore))
            let sealed40 = try XCTUnwrap(
                vm.sealActiveEpisodeIfNeeded(
                    trigger: .userSend,
                    incomingMillis: baseMillis + 120_000 + 1_800_000,
                    episodeStore: episodeStore
                )
            )
            XCTAssertEqual(sealed40.sealReason, .turnThreshold)
            XCTAssertEqual(sealed40.turnCount, 40)
            XCTAssertEqual(sealed40.sealReason.timelineDividerTitle(sealedAtMillis: sealed40.sealedAtMillis), "前文已归档")

            // Dedicated automation line: exempt from idleTimeout/crossDay, but STILL triggers turnThreshold!
            let autoLines = IOSPhoneAutomationLines(defaults: f.defaults)
            let prepared = await vm.preparePhoneAutomationConversation(actionID: "dedicated-turn", title: "专用巡检线", lines: autoLines)
            XCTAssertTrue(prepared)
            vm.reloadFromStore()
            let dedicatedId = try XCTUnwrap(vm.currentConversationId)
            let dedicatedKey = dedicatedId.toHexDashString()
            XCTAssertTrue(autoLines.keepsContextForNextRequest(conversationID: dedicatedKey))

            var dedicatedMsgs = [
                UIMessage.companion.user(prompt: "执行第 1 次"),
                UIMessage.companion.assistant(prompt: "完成第 1 次")
            ]
            vm.messages = dedicatedMsgs
            episodeStore.recordMessageTimestamp(conversationId: dedicatedKey, messageId: dedicatedMsgs.last!.id.toHexDashString(), timestampMillis: baseMillis)
            // +24 hours on dedicated line with 1 turn -> MUST NOT seal (idle/crossDay exempt).
            XCTAssertNil(
                vm.sealActiveEpisodeIfNeeded(
                    trigger: .userSend,
                    incomingMillis: baseMillis + 86_400_000,
                    automationLines: autoLines,
                    episodeStore: episodeStore
                )
            )

            // Grow dedicated line to 40 effective turns -> MUST seal with `.turnThreshold`.
            for idx in 2...40 {
                dedicatedMsgs.append(UIMessage.companion.user(prompt: "执行第 \(idx) 次"))
                dedicatedMsgs.append(UIMessage.companion.assistant(prompt: "完成第 \(idx) 次"))
            }
            vm.messages = dedicatedMsgs
            _ = await f.conversationStore.saveCurrent(messages: dedicatedMsgs)
            episodeStore.recordMessageTimestamp(conversationId: dedicatedKey, messageId: dedicatedMsgs.last!.id.toHexDashString(), timestampMillis: baseMillis + 86_460_000)

            let dedicatedSealed = try XCTUnwrap(
                vm.sealActiveEpisodeIfNeeded(
                    trigger: .userSend,
                    incomingMillis: baseMillis + 86_460_000 + 1_800_000,
                    automationLines: autoLines,
                    episodeStore: episodeStore
                )
            )
            XCTAssertEqual(dedicatedSealed.sealReason, .turnThreshold)

            // Execution line (`isExecutionLine: true`): triggers `.turnThreshold`, marks `.skippedShort`,
            // and NEVER posts proactive notification.
            let execCenter = NotificationCenter()
            var execNotifications = 0
            let execToken = execCenter.addObserver(
                forName: ChatEpisodeConstants.proactiveEpisodeSealedNotificationName,
                object: nil,
                queue: nil
            ) { _ in execNotifications += 1 }
            defer { execCenter.removeObserver(execToken) }

            _ = await f.conversationStore.newConversation()
            let execId = try XCTUnwrap(f.conversationStore.currentConversation?.id)
            let execKey = execId.toHexDashString()
            var execMsgs: [UIMessage] = []
            for idx in 1...40 {
                execMsgs.append(UIMessage.companion.user(prompt: "巡检第 \(idx) 轮"))
                execMsgs.append(UIMessage.companion.assistant(prompt: "巡检正常 \(idx)"))
            }
            _ = await f.conversationStore.save(messages: execMsgs, to: execId)
            episodeStore.recordMessageTimestamp(conversationId: execKey, messageId: execMsgs.last!.id.toHexDashString(), timestampMillis: baseMillis)

            let execSealed = try XCTUnwrap(
                vm.sealActiveEpisodeIfNeeded(
                    trigger: .scheduledWake,
                    incomingMillis: baseMillis + 1_800_000,
                    conversationId: execId,
                    messages: execMsgs,
                    isExecutionLine: true,
                    episodeStore: episodeStore,
                    notificationCenter: execCenter
                )
            )
            XCTAssertEqual(execSealed.sealReason, .turnThreshold)
            XCTAssertEqual(execSealed.distillationStatus, .skippedShort, "Execution line seals must skip distillation")
            XCTAssertEqual(execNotifications, 0, "Execution line seals must not emit proactive notification")

            // With a 32k context window even an active discussion can be under pressure.
            // Bulky text must still trigger tokenThreshold.
            _ = await f.conversationStore.newConversation()
            let tokenId = try XCTUnwrap(f.conversationStore.currentConversation?.id)
            let tokenKey = tokenId.toHexDashString()
            let largeChunk = String(repeating: "数据负载估算文本段落用于触发令牌阈值统计。", count: 900)
            let tokenMsgs = [
                UIMessage.companion.user(prompt: largeChunk),
                UIMessage.companion.assistant(prompt: largeChunk)
            ]
            _ = await f.conversationStore.save(messages: tokenMsgs, to: tokenId)
            episodeStore.recordMessageTimestamp(conversationId: tokenKey, messageId: tokenMsgs.last!.id.toHexDashString(), timestampMillis: baseMillis)

            let tokenSealed = try XCTUnwrap(
                vm.sealActiveEpisodeIfNeeded(
                    trigger: .userSend,
                    incomingMillis: baseMillis + 60_000,
                    conversationId: tokenId,
                    messages: tokenMsgs,
                    episodeStore: episodeStore
                )
            )
            XCTAssertEqual(tokenSealed.sealReason, .tokenThreshold)
            XCTAssertEqual(tokenSealed.sealReason.timelineDividerTitle(sealedAtMillis: tokenSealed.sealedAtMillis), "前文已归档")
        }
    }

    func testLegacyBackfillArchivesOnceWithoutDistillationAndKeepsLastFortyTurns() async throws {
        try await withFixture { f in
            let vm = ChatViewModel(
                settingsStore: SettingsStore(
                    userDefaults: f.defaults,
                    storageKey: "episode-backfill-\(UUID().uuidString)"
                ),
                sharedSettings: f.settings,
                autoGenerateResponses: false
            )
            vm.conversationStore = f.conversationStore
            vm.reloadFromStore()
            let convId = try XCTUnwrap(vm.currentConversationId)
            let convKey = convId.toHexDashString()
            let episodeStore = ChatEpisodeStore.shared
            defer { episodeStore.remove(conversationIds: [convKey]) }

            // Seed 230 turns (460 nodes > 400 threshold) into SQLite.
            var allMsgs: [UIMessage] = []
            for idx in 1...230 {
                allMsgs.append(UIMessage.companion.user(prompt: "存量第 \(idx) 轮监控消息"))
                allMsgs.append(UIMessage.companion.assistant(prompt: "存量第 \(idx) 轮回复汇总"))
            }
            _ = await f.conversationStore.saveCurrent(messages: allMsgs)

            // Reload hot window (capped at 400 nodes with `hasOlder == true`).
            _ = await f.conversationStore.selectConversation(id: convId)
            XCTAssertTrue(f.conversationStore.hasOlder(for: convId))

            let center = NotificationCenter.default
            var notifCount = 0
            let token = center.addObserver(
                forName: ChatEpisodeConstants.proactiveEpisodeSealedNotificationName,
                object: nil,
                queue: nil
            ) { _ in notifCount += 1 }
            defer { center.removeObserver(token) }

            vm.reloadFromStore()
            await vm.orchestratedStatusRefreshTask?.value
            XCTAssertLessThanOrEqual(vm.messages.count, 400)
            let backfilled = try XCTUnwrap(episodeStore.episodes(for: convKey).first)
            XCTAssertEqual(backfilled.sealReason, .legacyBackfill)
            XCTAssertEqual(backfilled.distillationStatus, .skippedShort, "legacyBackfill must never schedule LLM distillation")
            XCTAssertEqual(backfilled.startSeq, 0, "Backfill episode must cover from the very first unsealed node in SQLite")
            XCTAssertEqual(notifCount, 0, "legacyBackfill must not emit proactive notification")

            // Remaining hot zone must hold exactly the last 40 effective turns (80 messages).
            let remainingActive = episodeStore.unsealedNonSystemMessages(for: convKey, in: vm.messages)
            XCTAssertEqual(ChatEpisodeStore.countEffectiveTurns(in: remainingActive), 40)
            XCTAssertEqual(remainingActive.count, 80)

            // Running backfill again (both async and sync triggers) MUST be a single-shot no-op.
            await episodeStore.flushPendingWritesForTesting()
            let secondBackfill = await vm.ensureEpisodesLoadedAndBackfillIfNeeded(
                conversationId: convId,
                episodeStore: episodeStore,
                nowMillis: 1_733_560_060_000
            )
            XCTAssertNil(secondBackfill)
            XCTAssertNil(
                vm.sealActiveEpisodeIfNeeded(
                    trigger: .conversationOpen,
                    incomingMillis: 1_733_560_120_000,
                    messages: allMsgs,
                    episodeStore: episodeStore,
                    notificationCenter: center
                )
            )
            XCTAssertEqual(episodeStore.episodes(for: convKey).count, 1)
        }
    }

    func testDeletingBoundaryMessagePreservesHotZoneViaSeqAfterSQLiteReload() async throws {
        try await withFixture { f in
            let convId = try XCTUnwrap(f.conversationStore.currentConversation?.id)
            let convKey = convId.toHexDashString()
            let legacyDir = f.root.appendingPathComponent("ep-delete-boundary", isDirectory: true)
            let store1 = ChatEpisodeStore(storage: f.conversationStore.storage, baseDirectoryURL: legacyDir)

            let u1 = UIMessage.companion.user(prompt: "旧话题第一轮问题")
            let a1 = UIMessage.companion.assistant(prompt: "旧话题第一轮回答")
            let u2 = UIMessage.companion.user(prompt: "旧话题第二轮问题")
            let a2 = UIMessage.companion.assistant(prompt: "旧话题边界回答（即将被删除）")
            _ = await f.conversationStore.saveCurrent(messages: [u1, a1, u2, a2])

            let sealed = try XCTUnwrap(
                store1.sealCurrentEpisodeIfNeeded(
                    conversationId: convKey,
                    messages: [u1, a1, u2, a2],
                    reason: .manualNewTopic,
                    nowMillis: 1_733_560_000_000
                )
            )
            XCTAssertEqual(sealed.afterMessageId, a2.id.toHexDashString())
            await store1.flushPendingWritesForTesting()

            // Delete the exact boundary message `a2` and add a new active turn `u3`.
            let u3 = UIMessage.companion.user(prompt: "新话题首条提问")
            let afterDeletion = [u1, a1, u2, u3]
            _ = await f.conversationStore.saveCurrent(messages: afterDeletion)

            // Cold reload into a brand-new ChatEpisodeStore (persisted SQLite rows have empty `messageIds`).
            let store2 = ChatEpisodeStore(storage: f.conversationStore.storage, baseDirectoryURL: legacyDir)
            await store2.loadIfNeeded(conversationId: convKey)
            let reloadedEp = try XCTUnwrap(store2.episodes(for: convKey).first)
            XCTAssertTrue(reloadedEp.messageIds.isEmpty, "SQLite reload must not rely on persisted messageIds")

            let active = ChatEpisodeContextSupport.activeEpisodeMessages(
                from: afterDeletion,
                conversationId: convKey,
                store: store2
            )
            XCTAssertEqual(active.map { $0.id.toHexDashString() }, [u3.id.toHexDashString()])

            // Without `u3`, deleting `a2` must still leave the hot zone empty (not leak `u1..u2` back into context).
            XCTAssertTrue(store2.unsealedNonSystemMessages(for: convKey, in: [u1, a1, u2]).isEmpty)

            // Timeline divider anchors cleanly onto the surviving last message `u2` of the episode.
            let boundaries = store2.timelineBoundaries(conversationId: convKey, messages: afterDeletion)
            XCTAssertEqual(boundaries.count, 1)
            XCTAssertEqual(boundaries[0].afterMessageId, u2.id.toHexDashString())
        }
    }

    func testEpisodeRecallReadsOutOfWindowTranscriptViaSQLiteSeqRangeAndSearch() async throws {
        try await withFixture { f in
            let convId = try XCTUnwrap(f.conversationStore.currentConversation?.id)
            let convKey = convId.toHexDashString()
            let legacyDir = f.root.appendingPathComponent("ep-recall-oow", isDirectory: true)
            let store1 = ChatEpisodeStore(storage: f.conversationStore.storage, baseDirectoryURL: legacyDir)

            // Seal `ep_0001` at the very beginning of the conversation with unique markers.
            let oldU1 = UIMessage.companion.user(prompt: "记下代号琥珀密钥九八七六，预算 Quantum-4291 美元。")
            let oldA1 = UIMessage.companion.assistant(prompt: "已归档代号琥珀密钥九八七六与 Quantum-4291 预算细节。")
            _ = await f.conversationStore.saveCurrent(messages: [oldU1, oldA1])
            _ = store1.sealCurrentEpisodeIfNeeded(
                conversationId: convKey,
                messages: [oldU1, oldA1],
                reason: .manualNewTopic,
                nowMillis: 1_733_560_000_000
            )
            await store1.flushPendingWritesForTesting()

            // Append 420 newer messages (210 turns) so `ep_0001` is strictly outside the 400-node hot window.
            var fullMessages = [oldU1, oldA1]
            for idx in 1...210 {
                fullMessages.append(UIMessage.companion.user(prompt: "后续常规消息第 \(idx) 条"))
                fullMessages.append(UIMessage.companion.assistant(prompt: "后续常规回复第 \(idx) 条"))
            }
            _ = await f.conversationStore.saveCurrent(messages: fullMessages)

            // Re-select conversation so `conversationStore.currentMessages` holds ONLY the hot window.
            _ = await f.conversationStore.selectConversation(id: convId)
            XCTAssertTrue(f.conversationStore.hasOlder(for: convId))
            let windowIds = Set(f.conversationStore.currentMessages.map { $0.id.toHexDashString() })
            XCTAssertFalse(windowIds.contains(oldU1.id.toHexDashString()), "ep_0001 must be strictly outside the hot window")
            XCTAssertFalse(windowIds.contains(oldA1.id.toHexDashString()), "ep_0001 must be strictly outside the hot window")

            // Use a fresh ChatEpisodeStore so recall must hydrate from SQLite and read via `nodesInSeqRange` / `searchMessages`.
            let coldEpisodeStore = ChatEpisodeStore(storage: f.conversationStore.storage, baseDirectoryURL: legacyDir)

            // 1. Exact `episode_id` recall reads out-of-window verbatim transcript.
            let byIdRaw = await ChatEpisodeRecallTool.execute(
                arguments: #"{"episode_id":"ep_0001"}"#,
                currentConversationId: convId,
                conversationStore: f.conversationStore,
                episodeStore: coldEpisodeStore
            )
            let byIdObj = try XCTUnwrap(ChatToolCallParsing.jsonObject(byIdRaw))
            XCTAssertEqual(byIdObj["ok"] as? Bool, true)
            XCTAssertEqual(byIdObj["episode_id"] as? String, "ep_0001")
            let byIdTranscript = try XCTUnwrap(byIdObj["transcript"] as? String)
            XCTAssertTrue(byIdTranscript.contains("琥珀密钥九八七六"))
            XCTAssertTrue(byIdTranscript.contains("Quantum-4291"))

            // 2. Keyword `query` recall finds out-of-window `ep_0001` via SQLite `searchMessages`.
            let byQueryRaw = await ChatEpisodeRecallTool.execute(
                arguments: #"{"query":"琥珀密钥九八七六 Quantum-4291"}"#,
                currentConversationId: convId,
                conversationStore: f.conversationStore,
                episodeStore: coldEpisodeStore
            )
            let byQueryObj = try XCTUnwrap(ChatToolCallParsing.jsonObject(byQueryRaw))
            XCTAssertEqual(byQueryObj["ok"] as? Bool, true)
            XCTAssertEqual(byQueryObj["matched_episode_id"] as? String, "ep_0001")
            let byQueryTranscript = try XCTUnwrap(byQueryObj["transcript"] as? String)
            XCTAssertTrue(byQueryTranscript.contains("Quantum-4291"))
        }
    }

    func testEpisodeStoreShortCircuitsCoveredSeqsEnforcesLruCapAndCachesEffectiveTurns() async throws {
        try await withFixture { f in
            let legacyDir = f.root.appendingPathComponent("ep-lru-perf", isDirectory: true)
            let episodeStore = ChatEpisodeStore(
                storage: f.conversationStore.storage,
                baseDirectoryURL: legacyDir
            )

            // 1) Zero-decode `messageSeqsInRange` + short-circuit when `loadedFromSQLite` covers `windowStartSeq`.
            let convId = try XCTUnwrap(f.conversationStore.currentConversation?.id)
            let convKey = convId.toHexDashString()
            let u1 = UIMessage.companion.user(prompt: "第一轮提问")
            let a1 = UIMessage.companion.assistant(prompt: "第一轮回答")
            let u2 = UIMessage.companion.user(prompt: "第二轮提问")
            let a2 = UIMessage.companion.assistant(prompt: "第二轮回答")
            _ = await f.conversationStore.saveCurrent(messages: [u1, a1, u2, a2])

            let sealed = episodeStore.sealCurrentEpisodeIfNeeded(
                conversationId: convKey,
                messages: [u1, a1],
                reason: .manualNewTopic,
                nowMillis: 1_733_560_000_000
            )
            XCTAssertNotNil(sealed)
            await episodeStore.flushPendingWritesForTesting()

            let freshStore = ChatEpisodeStore(
                storage: f.conversationStore.storage,
                baseDirectoryURL: legacyDir
            )
            await freshStore.loadIfNeeded(conversationId: convKey, windowStartSeq: 1_024)
            XCTAssertEqual(freshStore.seqRangeQueriesForTesting, 1)

            // Switching back with same or greater `windowStartSeq` MUST short-circuit (0 extra queries).
            await freshStore.loadIfNeeded(conversationId: convKey, windowStartSeq: 1_024)
            await freshStore.loadIfNeeded(conversationId: convKey, windowStartSeq: 2_048)
            XCTAssertEqual(freshStore.seqRangeQueriesForTesting, 1)

            // Expanding window earlier (fromSeq < covered) triggers one zero-decode range lookup.
            await freshStore.loadIfNeeded(conversationId: convKey, windowStartSeq: 0)
            XCTAssertEqual(freshStore.seqRangeQueriesForTesting, 2)

            // A zero-cap store must trim once its sole in-flight hydration is finished.
            let zeroCapStore = ChatEpisodeStore(
                storage: f.conversationStore.storage,
                baseDirectoryURL: legacyDir,
                maxCachedNonActiveConversations: 0
            )
            await zeroCapStore.loadIfNeeded(conversationId: convKey, windowStartSeq: 0)
            XCTAssertTrue(zeroCapStore.cachedConversationKeys.isEmpty)

            // 2) Hot-zone `countEffectiveTurns` cache avoids full rescan on repeated calls & incremental appends.
            let turnMessages = [u2, a2]
            _ = freshStore.evaluateAutoSealReason(
                conversationId: convKey,
                existingMessages: [u1, a1] + turnMessages,
                incomingMillis: 1_733_560_060_000,
                exemptFromTimeSplits: true,
                tokenThreshold: nil
            )
            XCTAssertEqual(freshStore.effectiveTurnFullScansForTesting, 1)

            // Exact repeat -> cache hit (0 extra full scans).
            _ = freshStore.evaluateAutoSealReason(
                conversationId: convKey,
                existingMessages: [u1, a1] + turnMessages,
                incomingMillis: 1_733_560_070_000,
                exemptFromTimeSplits: true,
                tokenThreshold: nil
            )
            XCTAssertEqual(freshStore.effectiveTurnFullScansForTesting, 1)

            // Incremental append of one new turn -> O(delta) fast path (still 1 full scan total).
            let u3 = UIMessage.companion.user(prompt: "第三轮提问")
            let a3 = UIMessage.companion.assistant(prompt: "第三轮回答")
            _ = freshStore.evaluateAutoSealReason(
                conversationId: convKey,
                existingMessages: [u1, a1, u2, a2, u3, a3],
                incomingMillis: 1_733_560_080_000,
                exemptFromTimeSplits: true,
                tokenThreshold: nil
            )
            XCTAssertEqual(freshStore.effectiveTurnFullScansForTesting, 1)

            // 3) 12 non-active conversation LRU cap & memory-pressure eviction preserving active conversation.
            freshStore.setActiveConversation(convKey)
            var extraKeys: [String] = []
            for idx in 1...15 {
                let extraId = KotlinUuid.companion.random()
                let extraKey = extraId.toHexDashString()
                extraKeys.append(extraKey)
                let conv = Conversation.companion.ofId(
                    id: extraId,
                    assistantId: AssistantKt.DEFAULT_ASSISTANT_ID,
                    messages: [MessageNode.companion.of(message: UIMessage.companion.user(prompt: "LRU-\(idx)"))],
                    newConversation: false
                )
                _ = try await f.conversationStore.storage.saveConversation(conversation: conv)
                await freshStore.loadIfNeeded(conversationId: extraKey)
            }
            XCTAssertLessThanOrEqual(
                freshStore.cachedConversationCount,
                ChatEpisodeStore.maxCachedNonActiveConversations + 1,
                "Episode cache must enforce 12 non-active + 1 active LRU bound"
            )
            XCTAssertTrue(freshStore.cachedConversationKeys.contains(convKey), "Active conversation must not be evicted by LRU")
            XCTAssertFalse(freshStore.cachedConversationKeys.contains(extraKeys[0]), "Oldest non-active conversation must be evicted")
            XCTAssertTrue(freshStore.cachedConversationKeys.contains(extraKeys[14]), "Most recently accessed conversation must remain cached")

            // Memory warning evicts all non-active conversations while keeping active conversation intact.
            freshStore.handleMemoryWarning(preservingConversationId: convKey)
            XCTAssertEqual(freshStore.cachedConversationKeys, [convKey])
        }
    }

    // MARK: - Test Fixture

    private struct Fixture {
        let root: URL
        let defaults: UserDefaults
        let settings: IOSSharedSettingsStore
        let conversationStore: IOSConversationStore
        let persistence: IOSMemoryPersistence
        let audit: IOSMemoryWriteAuditStore
        let model: Model
        let providerSetting: ProviderSetting

        @MainActor
        func extraction(writesEnabled: @escaping () -> Bool = { true }) -> IOSMemoryExtractionCoordinator {
            let coordinator = IOSMemoryExtractionCoordinator(defaults: defaults, persistence: persistence, audit: audit)
            coordinator.configure(settings: settings, conversations: conversationStore, writesEnabled: writesEnabled)
            return coordinator
        }
    }

    private func withFixture(contextWindow: Int32 = 32_000, _ body: @MainActor (Fixture) async throws -> Void) async throws {
        let originalMemories = IosMemoryFactory.shared.snapshotRecords()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ChatEpisodeTests-\(UUID().uuidString)")
        let suiteName = "ChatEpisodeTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer {
            IosMemoryFactory.shared.replaceAll(records: originalMemories)
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: root)
        }

        IosMemoryFactory.shared.replaceAll(records: [])
        let memoryURL = root.appendingPathComponent("memories/memories.json")
        let persistence = IOSMemoryPersistence(fileURL: memoryURL)
        persistence.load()

        let convDir = root.appendingPathComponent("conversations", isDirectory: true)
        try FileManager.default.createDirectory(at: convDir, withIntermediateDirectories: true)
        let conversationStore = IOSConversationStore(baseDirectory: convDir)
        await conversationStore.bootstrap()

        var credentials: [String: String] = [:]
        let settings = IOSSharedSettingsStore(
            userDefaults: defaults,
            loadCredential: { credentials[$0] },
            storeCredential: { credentials[$0] = $1; return true },
            deleteCredential: { credentials.removeValue(forKey: $0); return true }
        )
        let model = Model(
            modelId: "episode-test-model",
            displayName: "Episode Test",
            id: KotlinUuid.companion.random(),
            type: .chat,
            customHeaders: [],
            customBodies: [],
            inputModalities: [],
            outputModalities: [],
            abilities: [],
            tools: Set<BuiltInTools>(),
            contextWindowTokens: KotlinInt(value: contextWindow),
            providerOverwrite: nil
        )
        let providerSetting = ProviderSetting.OpenAI(
            id: KotlinUuid.companion.random(),
            enabled: true,
            name: "Episode Test Provider",
            models: [model],
            balanceOption: BalanceOption(enabled: false, apiPath: "", resultPath: ""),
            builtIn: false,
            descriptionText: nil,
            shortDescriptionText: nil,
            apiKey: "test-key",
            baseUrl: "https://example.test/v1",
            chatCompletionsPath: "/chat/completions",
            useResponseApi: false,
            authMode: .apiKey,
            brand: .generic
        )
        _ = settings.addProvider(providerSetting)
        settings.setCurrentChatModelId(model.id.toHexDashString())
        settings.setCompressModelId(model.id.toHexDashString())
        settings.setMemoryRuntimeEnabled(core: true, shortTerm: true, longTerm: true)

        let fixture = Fixture(
            root: root,
            defaults: defaults,
            settings: settings,
            conversationStore: conversationStore,
            persistence: persistence,
            audit: IOSMemoryWriteAuditStore(userDefaults: defaults),
            model: model,
            providerSetting: providerSetting
        )
        try await body(fixture)
    }

    private final class EpisodeStubProvider: IOSAgentTextProvider, @unchecked Sendable {
        let handler: @MainActor (String) async throws -> String

        init(_ handler: @escaping @MainActor (String) async throws -> String) {
            self.handler = handler
        }

        func generateText(
            providerSetting: ProviderSetting,
            messages: [UIMessage],
            params: TextGenerationParams
        ) async throws -> MessageChunk {
            let prompt = messages.map { $0.toText() }.joined(separator: "\n")
            let output = try await handler(prompt)
            return MessageChunk(
                id: "ep-distill-chunk",
                model: params.model.modelId,
                choices: [
                    UIMessageChoice(
                        index: 0,
                        delta: nil,
                        message: UIMessage.companion.assistant(prompt: output),
                        finishReason: "stop"
                    )
                ],
                usage: nil
            )
        }
    }
}
