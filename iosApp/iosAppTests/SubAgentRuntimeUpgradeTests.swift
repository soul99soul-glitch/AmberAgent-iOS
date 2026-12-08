import BackgroundTasks
import UIKit
import XCTest
@preconcurrency import Shared
@testable import iosApp

@MainActor
final class SubAgentRuntimeUpgradeTests: IOSOrchestrationToolTestCase {

    override func setUp() async throws {
        try await super.setUp()
        IOSOrchestrationEphemeralRegistry.resetForTesting()
    }

    override func tearDown() async throws {
        IOSOrchestrationEphemeralRegistry.resetForTesting()
        try await super.tearDown()
    }

    // MARK: - 1. DQ 随机不撞脸 nickname 分配

    func testSpawnAssignsNonNilNonDuplicateDQNicknamesAndWrapsAfterPoolExhausted() async throws {
        let base = makeTempDirectory("DQNicknames")
        defer { try? FileManager.default.removeItem(at: base) }
        let store = makeStore(directory: base)
        await store.newConversation()
        let parentId = try XCTUnwrap(store.currentConversation?.id)
        let db = makeDatabase(directory: base)
        let scheduler = FakeBackgroundScheduler()
        let service = makeService(
            store: store,
            db: db,
            scheduler: scheduler,
            currentConversationId: { parentId },
            maxConcurrentRuns: 10
        )

        let dqPool = Set(ChatSubAgentPixelSpriteLibrary.spriteNames)
        XCTAssertEqual(dqPool.count, 24)

        var seenNicknames: [String] = []
        var seenAgentPaths = Set<String>()
        for index in 0..<dqPool.count {
            let result = parseJSON(await service.execute(
                toolName: "spawn_agent",
                arguments: spawnArguments(taskName: "scout_\(index)", message: "侦察分支 \(index)"),
                providerSetting: makeProviderSetting(),
                params: makeParams(),
                runId: "dq-parent-\(index)"
            ))
            XCTAssertEqual(result["ok"] as? Bool, true)
            let nickname = try XCTUnwrap(result["nickname"] as? String)
            XCTAssertTrue(dqPool.contains(nickname), "分配的昵称 \(nickname) 必须来自 DQ 像素名池")
            let agentPath = try XCTUnwrap(result["agent_path"] as? String)
            XCTAssertTrue(seenAgentPaths.insert(agentPath).inserted, "agentPath 必须保持路由唯一")
            seenNicknames.append(nickname)

            let childHex = try XCTUnwrap(result["child_thread_id"] as? String)
            let loadedEdge = try await db.threadEdgeDao().edgeFor(childThreadId: childHex)
            let edge = try XCTUnwrap(loadedEdge)
            XCTAssertEqual(edge.nickname, nickname, "thread_edge.nickname 必须持久化且非 nil")
        }

        XCTAssertEqual(Set(seenNicknames).count, dqPool.count, "前 24 个活跃兄弟线程必须全部不撞脸")

        // 第 25 个兄弟线程在 24 个全部占满后放开随机，仍返回合法非空 DQ 名。
        let overflow = parseJSON(await service.execute(
            toolName: "spawn_agent",
            arguments: spawnArguments(taskName: "scout_overflow", message: "第 25 路侦察"),
            providerSetting: makeProviderSetting(),
            params: makeParams(),
            runId: "dq-parent-overflow"
        ))
        XCTAssertEqual(overflow["ok"] as? Bool, true)
        let overflowNickname = try XCTUnwrap(overflow["nickname"] as? String)
        XCTAssertTrue(dqPool.contains(overflowNickname))

        // list_agents 暴露所有子线程的 DQ nickname。
        let listed = parseJSON(await service.execute(
            toolName: "list_agents",
            arguments: "{}",
            providerSetting: makeProviderSetting(),
            params: makeParams(),
            runId: "dq-list",
            conversationId: parentId
        ))
        let threads = try XCTUnwrap(listed["threads"] as? [[String: Any]])
        XCTAssertEqual(threads.count, 25)
        XCTAssertTrue(threads.allSatisfy {
            guard let name = $0["nickname"] as? String else { return false }
            return dqPool.contains(name)
        })
    }

    // MARK: - 2. 轻量跑腿（ephemeral）vs 重型子线程（durable）两档分流

    func testEphemeralSubAgentDeliversFinalAnswerAndCleansUpTemporarySession() async throws {
        let base = makeTempDirectory("EphemeralCleanup")
        defer { try? FileManager.default.removeItem(at: base) }
        let store = makeStore(directory: base)
        await store.newConversation()
        let parentId = try XCTUnwrap(store.currentConversation?.id)
        let parentHex = parentId.toHexDashString()
        let db = makeDatabase(directory: base)
        let scheduler = FakeBackgroundScheduler()
        let service = makeService(
            store: store,
            db: db,
            scheduler: scheduler,
            currentConversationId: { parentId }
        )

        let rawArgs = IOSWorkspaceStore.json([
            "task_name": "quick_check",
            "message": "核查发布版本号与变更摘要",
            "fork_turns": "none",
            "execution_mode": "ephemeral"
        ])
        let spawned = parseJSON(await service.execute(
            toolName: "spawn_agent",
            arguments: rawArgs,
            providerSetting: makeProviderSetting(),
            params: makeParams(),
            runId: "ephemeral-parent-run"
        ))
        XCTAssertEqual(spawned["ok"] as? Bool, true)
        XCTAssertEqual(spawned["execution_mode"] as? String, "ephemeral")
        let childHex = try XCTUnwrap(spawned["child_thread_id"] as? String)
        let childId = KotlinUuid.companion.parse(uuidString: childHex)
        let handoff = try XCTUnwrap(scheduler.startedHandoff)
        XCTAssertTrue(IOSOrchestrationEphemeralRegistry.isEphemeral(childHex))
        let loadedBeforeTerminal = try await store.loadConversationForOrchestration(childId)
        XCTAssertNotNil(loadedBeforeTerminal)

        let finalMessages = handoff.displayMessages + [
            UIMessage.companion.assistant(prompt: #"<｜DSML｜invoke name="subagent_report"><｜DSML｜parameter name="summary">已核实：当前版本为 v2.4.1，无破坏性改动。</｜DSML｜parameter><｜DSML｜parameter name="findings">["版本一致"]</｜DSML｜parameter></｜DSML｜invoke>"#)
        ]
        await service.notifyRunTerminal(
            conversationId: childId,
            runId: handoff.runId,
            finalMessages: finalMessages,
            displayBaseline: handoff.displayMessages,
            terminalStatus: .completed,
            terminalReason: nil
        )

        // FINAL_ANSWER 正常投递到父线程 mailbox。
        let pending = try await db.mailboxDao().pendingForRecipient(recipientId: parentHex)
        let finalEnvelope = try XCTUnwrap(pending.first { $0.type == MailboxEnvelopeType.finalAnswer.name })
        XCTAssertTrue(finalEnvelope.payload.contains("已核实：当前版本为 v2.4.1"))
        XCTAssertTrue(finalEnvelope.payload.contains("- 版本一致"))
        XCTAssertFalse(finalEnvelope.payload.contains("DSML"))
        let message = amberMailboxMessage(
            envelopeId: finalEnvelope.id,
            authorThreadId: finalEnvelope.authorThreadId,
            type: finalEnvelope.type,
            payload: finalEnvelope.payload
        )
        let nickname = try XCTUnwrap(spawned["nickname"] as? String)
        let returnedNickname = IOSSubAgentOutputProjection.mailboxPixelNickname(in: message)
        XCTAssertEqual(returnedNickname, nickname)
        let returnedItem = ChatSubAgentResultItem(
            id: "returned", sender: finalEnvelope.authorThreadId, nickname: returnedNickname, displayText: "已核实"
        )
        XCTAssertEqual(returnedItem.displayName, nickname)
        XCTAssertEqual(ChatSubAgentPixelSpriteLibrary.spriteName(for: returnedItem.avatarIdentity), nickname)

        // 临时会话已自动清理、边标为 Closed，不再污染主会话列表与 SQLite 存储。
        let loadedEdgeAfter = try await db.threadEdgeDao().edgeFor(childThreadId: childHex)
        let edgeAfter = try XCTUnwrap(loadedEdgeAfter)
        XCTAssertEqual(edgeAfter.status, IOSThreadOrchestrationToolService.EdgeStatus.closed)
        XCTAssertFalse(IOSOrchestrationEphemeralRegistry.isEphemeral(childHex))
        let existsAfter = try await store.conversationExistsOrThrow(id: childId)
        XCTAssertFalse(existsAfter, "ephemeral 子代理收口后不应残留在 SQLite 会话库")
        XCTAssertFalse(store.summaries.contains { $0.id == childId })
    }

    func testEphemeralCleanupPreservesLongReportsAndOpenTranscripts() async throws {
        let base = makeTempDirectory("EphemeralTranscriptRetention")
        defer { try? FileManager.default.removeItem(at: base) }
        let store = makeStore(directory: base)
        await store.newConversation()
        let parentId = try XCTUnwrap(store.currentConversation?.id)
        let db = makeDatabase(directory: base)
        let scheduler = FakeBackgroundScheduler()
        let service = makeService(store: store, db: db, scheduler: scheduler, currentConversationId: { parentId })

        for (taskName, viewing, report) in [
            ("long_report", false, String(repeating: "事实与依据。", count: 400)),
            ("open_transcript", true, "已完成核对。")
        ] {
            let launched = parseJSON(await service.execute(
                toolName: "spawn_agent",
                arguments: IOSWorkspaceStore.json([
                    "task_name": taskName, "message": "核查", "fork_turns": "none", "execution_mode": "ephemeral"
                ]),
                providerSetting: makeProviderSetting(),
                params: makeParams(),
                runId: "parent-\(taskName)"
            ))
            let childHex = try XCTUnwrap(launched["child_thread_id"] as? String)
            let childId = KotlinUuid.companion.parse(uuidString: childHex)
            let handoff = try XCTUnwrap(scheduler.startedHandoff)
            let reportMessage = UIMessage.companion.assistant(prompt: report)
            let finalMessages = handoff.displayMessages + [reportMessage]
            let persisted = await IOSOrchestrationPersistence.persistTargetMessages(
                store: store, conversationId: childId, messages: finalMessages
            )
            XCTAssertTrue(persisted)
            IOSOrchestrationEphemeralRegistry.setTranscriptVisible(childHex, visible: viewing)
            defer { IOSOrchestrationEphemeralRegistry.setTranscriptVisible(childHex, visible: false) }

            await service.notifyRunTerminal(
                conversationId: childId,
                runId: handoff.runId,
                finalMessages: finalMessages,
                displayBaseline: handoff.displayMessages,
                terminalStatus: .completed
            )

            let stored = try await store.loadConversationForOrchestration(childId)
            XCTAssertEqual(stored?.currentMessages.last?.toText(), report)
            let edge = try await db.threadEdgeDao().edgeFor(childThreadId: childHex)
            XCTAssertEqual(edge?.status, IOSThreadOrchestrationToolService.EdgeStatus.open)
            let envelopes = try await db.mailboxDao().pendingForRecipient(recipientId: parentId.toHexDashString())
            let delivered = try XCTUnwrap(envelopes.first { $0.parentTurnId == handoff.runId })
            if !viewing {
                XCTAssertTrue(delivered.payload.contains(reportMessage.id.toHexDashString()))
                XCTAssertTrue(delivered.payload.contains("session_read"))
            }
        }
    }

    func testForegroundSpawnAdvertisesExecutionModeAndDecisionCheckpointsStayDurable() throws {
        let tool = try XCTUnwrap(ChatStaticToolDeclarationCache.baseBlock3Tools.first { $0.name == "spawn_agent" })
        let json = try XCTUnwrap(tool.parametersJsonSchema())
        let schema = try XCTUnwrap(ChatToolCallParsing.jsonObject(json))
        let properties = try XCTUnwrap(schema["properties"] as? [String: Any])
        let executionMode = try XCTUnwrap(properties["execution_mode"] as? [String: Any])
        XCTAssertEqual(executionMode["enum"] as? [String], ["ephemeral", "durable"])
        XCTAssertEqual(Set(schema["required"] as? [String] ?? []), ["task_name", "message"])
        XCTAssertEqual(IOSOrchestrationLaunchPolicy.resolveExecutionMode(
            arguments: ["execution_mode": "ephemeral"],
            roleId: "explorer",
            forkTurns: "none",
            checkpointPolicy: "pause_for_decision"
        ), .durable)
    }

    func testDurableSubAgentRetainsPersistedSessionAndInvalidExecutionModeIsRejected() async throws {
        let base = makeTempDirectory("DurableRetain")
        defer { try? FileManager.default.removeItem(at: base) }
        let store = makeStore(directory: base)
        await store.newConversation()
        let parentId = try XCTUnwrap(store.currentConversation?.id)
        let db = makeDatabase(directory: base)
        let scheduler = FakeBackgroundScheduler()
        let service = makeService(
            store: store,
            db: db,
            scheduler: scheduler,
            currentConversationId: { parentId }
        )

        let invalid = parseJSON(await service.execute(
            toolName: "spawn_agent",
            arguments: IOSWorkspaceStore.json([
                "task_name": "bad_mode",
                "message": "测试非法模式",
                "execution_mode": "turbo"
            ]),
            providerSetting: makeProviderSetting(),
            params: makeParams(),
            runId: "invalid-mode-run"
        ))
        XCTAssertEqual(invalid["ok"] as? Bool, false)
        XCTAssertEqual(invalid["error"] as? String, IOSThreadOrchestrationToolService.ErrorCode.invalidArguments)

        let durableSpawn = parseJSON(await service.execute(
            toolName: "spawn_agent",
            arguments: IOSWorkspaceStore.json([
                "task_name": "deep_study",
                "message": "持续多轮跟踪竞争对手策略",
                "execution_mode": "durable"
            ]),
            providerSetting: makeProviderSetting(),
            params: makeParams(),
            runId: "durable-parent-run"
        ))
        XCTAssertEqual(durableSpawn["ok"] as? Bool, true)
        XCTAssertEqual(durableSpawn["execution_mode"] as? String, "durable")
        let childHex = try XCTUnwrap(durableSpawn["child_thread_id"] as? String)
        let childId = KotlinUuid.companion.parse(uuidString: childHex)
        let handoff = try XCTUnwrap(scheduler.startedHandoff)

        await service.notifyRunTerminal(
            conversationId: childId,
            runId: handoff.runId,
            finalMessages: handoff.displayMessages + [UIMessage.companion.assistant(prompt: "首轮调研完成。")],
            displayBaseline: handoff.displayMessages,
            terminalStatus: .completed,
            terminalReason: nil
        )

        let existsAfter = try await store.conversationExistsOrThrow(id: childId)
        XCTAssertTrue(existsAfter, "durable 子线程完成后必须保留持久化会话以支持多轮跟进")
        let loadedEdgeAfter = try await db.threadEdgeDao().edgeFor(childThreadId: childHex)
        let edgeAfter = try XCTUnwrap(loadedEdgeAfter)
        XCTAssertEqual(edgeAfter.status, IOSThreadOrchestrationToolService.EdgeStatus.open)
    }

    // MARK: - 3. 主动任务 / 巡检绑定 DQ 像素帮手并持久化

    func testWakeTaskAndProactiveStoreBindAndPersistDQPixelHelpers() throws {
        let base = makeTempDirectory("ProactiveDQHelper")
        defer { try? FileManager.default.removeItem(at: base) }
        let fileURL = base.appendingPathComponent("wake-tasks.json")
        let dqPool = Set(ChatSubAgentPixelSpriteLibrary.spriteNames)

        let store = IOSWakeTaskStore(fileURL: fileURL)
        let conversationID = UUID().uuidString
        let origin = IOSWakeOrigin(userMessageID: "msg-1", userText: "帮我每小时盯一下发版状态")
        let task1 = try store.schedule(
            conversationID: conversationID,
            sourceRunID: "run-1",
            origin: origin,
            title: "监控主干发版状态",
            prompt: "检查最新版本并汇报",
            fireAt: nil,
            event: nil,
            requiresForeground: false,
            requestID: "req-wake-1",
            intervalMinutes: 60,
            watchCondition: "出现新版本号"
        )
        let task2 = try store.schedule(
            conversationID: conversationID,
            sourceRunID: "run-2",
            origin: origin,
            title: "监控夜间构建健康度",
            prompt: "检查 CI 状态",
            fireAt: nil,
            event: nil,
            requiresForeground: false,
            requestID: "req-wake-2",
            intervalMinutes: 120,
            watchCondition: "出现红灯"
        )

        let helper1 = try XCTUnwrap(task1.pixelHelperName)
        let helper2 = try XCTUnwrap(task2.pixelHelperName)
        XCTAssertTrue(dqPool.contains(helper1))
        XCTAssertTrue(dqPool.contains(helper2))
        XCTAssertNotEqual(helper1, helper2, "两条活跃巡检任务应优先分配不同的 DQ 像素帮手")

        // 重新从磁盘加载，验证同一条巡检持久复用同一个老熟人小人。
        let reloaded = IOSWakeTaskStore(fileURL: fileURL)
        XCTAssertEqual(reloaded.task(id: task1.id)?.pixelHelperName, helper1)
        XCTAssertEqual(reloaded.task(id: task2.id)?.pixelHelperName, helper2)

        // 结论卡片 payload 正确序列化并保留像素帮手名。
        let cardPayload = ChatExecutionCardPayload(
            taskId: task1.id,
            executionConversationId: UUID().uuidString,
            runId: "exec-1",
            status: ChatExecutionCardStatus.triggered.rawValue,
            title: task1.title,
            pixelHelperName: task1.resolvedPixelHelperName
        )
        let encodedCard = try JSONEncoder().encode(cardPayload)
        let decodedCard = try JSONDecoder().decode(ChatExecutionCardPayload.self, from: encodedCard)
        XCTAssertEqual(decodedCard.pixelHelperName, helper1)
        XCTAssertEqual(decodedCard.resolvedPixelHelperName, helper1)

        // 云端主动监控 / 提醒卡片持久化绑定存储。
        let defaults = isolatedDefaults()
        let helperStore = IOSProactivePixelHelperStore(
            userDefaults: defaults,
            storageKey: "test.proactive.helpers"
        )
        let monitorHelper = helperStore.helperName(forKey: "watchtower:mon_release")
        let wakeupHelper = helperStore.helperName(forKey: "wakeup:wk_morning")
        XCTAssertTrue(dqPool.contains(monitorHelper))
        XCTAssertTrue(dqPool.contains(wakeupHelper))
        XCTAssertNotEqual(monitorHelper, wakeupHelper)

        let reloadedHelperStore = IOSProactivePixelHelperStore(
            userDefaults: defaults,
            storageKey: "test.proactive.helpers"
        )
        XCTAssertEqual(reloadedHelperStore.helperName(forKey: "watchtower:mon_release"), monitorHelper)
        XCTAssertEqual(reloadedHelperStore.helperName(forKey: "wakeup:wk_morning"), wakeupHelper)
    }

    // MARK: - 4. 异构模型池跨 Provider 打散 + 422/429 自动换池重试 1 次成功

    func testModelPoolSpreadsConcurrentDispatchesAcrossDistinctProviders() {
        let pool = IOSSubAgentModelPool()
        let providerA = makeProvider(name: "OpenAI")
        let providerB = makeProvider(name: "Claude")
        let providerC = makeProvider(name: "Gemini")

        let candidates: [IOSSubAgentModelPool.Candidate] = [
            .init(model: makePoolModel(id: KotlinUuid.companion.random(), modelId: "gpt-a1", displayName: "A1"), provider: providerA, configuredReasoning: nil, supportedReasoning: [.high]),
            .init(model: makePoolModel(id: KotlinUuid.companion.random(), modelId: "gpt-a2", displayName: "A2"), provider: providerA, configuredReasoning: nil, supportedReasoning: [.high]),
            .init(model: makePoolModel(id: KotlinUuid.companion.random(), modelId: "claude-b1", displayName: "B1"), provider: providerB, configuredReasoning: nil, supportedReasoning: [.high]),
            .init(model: makePoolModel(id: KotlinUuid.companion.random(), modelId: "claude-b2", displayName: "B2"), provider: providerB, configuredReasoning: nil, supportedReasoning: [.high]),
            .init(model: makePoolModel(id: KotlinUuid.companion.random(), modelId: "gemini-c1", displayName: "C1"), provider: providerC, configuredReasoning: nil, supportedReasoning: [.high]),
        ]

        let pick1 = pool.select(from: candidates, activeModelCounts: [:], activeProviderCounts: [:])
        let pick2 = pool.select(from: candidates, activeModelCounts: [:], activeProviderCounts: [:])
        let pick3 = pool.select(from: candidates, activeModelCounts: [:], activeProviderCounts: [:])

        let selectedProviders = [pick1?.providerId, pick2?.providerId, pick3?.providerId].compactMap { $0 }
        XCTAssertEqual(Set(selectedProviders).count, 3, "连续 3 次派发应优先跨 3 家不同 provider 打散，避免扎堆撞单家限流/风控")
    }

    func testFallbackReasonClassifierMatches422ModerationAnd429RateLimit() {
        XCTAssertEqual(
            IOSSubAgentModelPool.fallbackReason(forProviderFailure: "HTTP 422 Unprocessable Entity: output new_sensitive (1027)"),
            .contentModeration422
        )
        XCTAssertEqual(
            IOSSubAgentModelPool.fallbackReason(forProviderFailure: "output new_sensitive (1027)"),
            .contentModeration422
        )
        XCTAssertEqual(
            IOSSubAgentModelPool.fallbackReason(forProviderFailure: "HTTP 429 Too Many Requests"),
            .rateLimited429
        )
        XCTAssertEqual(
            IOSSubAgentModelPool.fallbackReason(forProviderFailure: "RESOURCE_EXHAUSTED: quota exceeded"),
            .rateLimited429
        )
        XCTAssertNil(IOSSubAgentModelPool.fallbackReason(forProviderFailure: "HTTP 500 internal error for order 14220"))
        XCTAssertNil(IOSSubAgentModelPool.fallbackReason(forProviderFailure: "OpenAI request failed: 400 invalid reference 429"))
        XCTAssertNil(IOSSubAgentModelPool.fallbackReason(forProviderFailure: "HTTP 401: unauthorized on a rate limit endpoint"))
    }

    func testSubAgentRunnerAutomaticallyFallsBackOnceOn422SensitiveAnd429RateLimit() async throws {
        let providerA = makeProvider(name: "VendorA")
        let providerB = makeProvider(name: "VendorB")
        let modelA = makePoolModel(id: KotlinUuid.companion.random(), modelId: "vendor-a-model", displayName: "Vendor A")
        let modelB = makePoolModel(id: KotlinUuid.companion.random(), modelId: "vendor-b-model", displayName: "Vendor B")
        let fallbackCandidates = [
            IOSSubAgentModelPool.Candidate(model: modelA, provider: providerA, configuredReasoning: nil, supportedReasoning: [.medium]),
            IOSSubAgentModelPool.Candidate(model: modelB, provider: providerB, configuredReasoning: nil, supportedReasoning: [.high])
        ]

        // 场景 A：422 output new_sensitive (1027) 自动换池到不同 provider 重试 1 次成功。
        let provider422 = FailThenSucceedProvider(
            failOnProviderId: providerA.id.toHexDashString(),
            failureMessage: "HTTP 422: output new_sensitive (1027)",
            successReply: "换池到 VendorB 后顺利完成调研。"
        )
        let runner422 = SubAgentRunner(taskStore: IOSAdvancedTaskStore(userDefaults: isolatedDefaults()))
        let raw422 = await runner422.runViaEngine(
            objective: "整理行业竞品要点",
            roleId: "explorer",
            providerSetting: providerA,
            modelId: modelA.modelId,
            modelOverride: modelA,
            parentToolExecutors: [:],
            provider: provider422,
            fallbackCandidates: fallbackCandidates
        )
        let json422 = parseJSON(raw422)
        XCTAssertEqual(json422["ok"] as? Bool, true)
        XCTAssertEqual(json422["pool_fallback_reason"] as? String, IOSSubAgentModelPool.PoolFallbackReason.contentModeration422.rawValue)
        XCTAssertEqual(json422["pool_fallback_to_model"] as? String, "vendor-b-model")
        XCTAssertEqual(json422["pool_fallback_to_provider"] as? String, "VendorB")
        let calls422 = await provider422.invokedModelIds
        XCTAssertEqual(calls422, ["vendor-a-model", "vendor-b-model"])

        // 场景 B：429 限流自动换池重试 1 次成功。
        let provider429 = FailThenSucceedProvider(
            failOnProviderId: providerA.id.toHexDashString(),
            failureMessage: "HTTP 429 Too Many Requests: rate_limit",
            successReply: "换池避开限流后完成核查。"
        )
        let runner429 = SubAgentRunner(taskStore: IOSAdvancedTaskStore(userDefaults: isolatedDefaults()))
        let raw429 = await runner429.runViaEngine(
            objective: "核对最新数据",
            roleId: "explorer",
            providerSetting: providerA,
            modelId: modelA.modelId,
            modelOverride: modelA,
            parentToolExecutors: [:],
            provider: provider429,
            fallbackCandidates: fallbackCandidates
        )
        let json429 = parseJSON(raw429)
        XCTAssertEqual(json429["ok"] as? Bool, true)
        XCTAssertEqual(json429["pool_fallback_reason"] as? String, IOSSubAgentModelPool.PoolFallbackReason.rateLimited429.rawValue)
        let calls429 = await provider429.invokedModelIds
        XCTAssertEqual(calls429, ["vendor-a-model", "vendor-b-model"])

        // 场景 C：主池与备池都返回 429 时严格最多重试 1 次，防死循环。
        let alwaysFail429 = FailThenSucceedProvider(
            failOnProviderId: nil,
            failureMessage: "HTTP 429 Too Many Requests",
            successReply: ""
        )
        let runnerBounded = SubAgentRunner(taskStore: IOSAdvancedTaskStore(userDefaults: isolatedDefaults()))
        let rawBounded = await runnerBounded.runViaEngine(
            objective: "验证防死循环",
            roleId: "explorer",
            providerSetting: providerA,
            modelId: modelA.modelId,
            modelOverride: modelA,
            parentToolExecutors: [:],
            provider: alwaysFail429,
            fallbackCandidates: fallbackCandidates
        )
        let jsonBounded = parseJSON(rawBounded)
        XCTAssertEqual(jsonBounded["ok"] as? Bool, false)
        let callsBounded = await alwaysFail429.invokedModelIds
        XCTAssertEqual(callsBounded.count, 2, "换池容错严格限制最多重试 1 次，绝不死循环")
    }

    func testBackgroundExecutorSubAgentFallsBackToDifferentProviderOn422() async throws {
        let base = makeTempDirectory("BGExecutorFallback422")
        defer { try? FileManager.default.removeItem(at: base) }
        let store = makeStore(directory: base)
        await store.bootstrap()
        let conversationId = try XCTUnwrap(store.currentConversation?.id)

        let modelA = makePoolModel(id: KotlinUuid.companion.random(), modelId: "bg-primary-422", displayName: "Primary")
        let modelB = makePoolModel(id: KotlinUuid.companion.random(), modelId: "bg-backup-ok", displayName: "Backup")
        let providerA = ProviderSetting.OpenAI(
            id: KotlinUuid.companion.random(),
            enabled: true,
            name: "PrimaryVendor",
            models: [modelA],
            balanceOption: BalanceOption(enabled: false, apiPath: "", resultPath: ""),
            builtIn: false,
            descriptionText: nil,
            shortDescriptionText: nil,
            apiKey: "test-key-a",
            baseUrl: "https://primary.example.test",
            chatCompletionsPath: "/chat/completions",
            useResponseApi: false,
            authMode: .apiKey,
            brand: .generic
        )
        let providerB = makePoolClaudeProvider(id: KotlinUuid.companion.random(), model: modelB)
        let sharedSettings = makePoolSettings(
            modelA: modelA,
            providerA: providerA,
            modelB: modelB,
            providerB: providerB
        )
        let runtime = ChatToolRuntime(
            settingsStore: SettingsStore(),
            sharedSettings: sharedSettings,
            localToolExecutor: nil,
            searchTransport: StubSearchTransport(),
            mcpManager: IOSMcpManager(serverProvider: { [] })
        )
        let scriptedProvider = FailThenSucceedProvider(
            failOnProviderId: providerA.id.toHexDashString(),
            failureMessage: "HTTP 422: output new_sensitive (1027)",
            successReply: "后台子代理换池后顺利产出结论。"
        )
        let keepAlive = BackgroundGenerationKeepAlive(
            beginBackgroundTask: { _, _ in UIBackgroundTaskIdentifier(rawValue: 1) },
            endBackgroundTask: { _ in },
            submitTaskRequest: { _ in },
            cancelTaskRequest: { _ in },
            registerLaunchHandler: { _, _ in true },
            isApplicationForeground: { true },
            audioKeepAlive: StubAudioKeepAlive(),
            isAudioKeepAliveEnabled: { false }
        )
        let coordinator = IOSChatBackgroundGenerationCoordinator(
            keepAlive: keepAlive,
            provider: scriptedProvider
        )
        coordinator.configure(
            conversationStore: store,
            toolRuntime: runtime,
            sharedSettings: sharedSettings
        )

        let runId = UUID().uuidString
        let userMsg = UIMessage.companion.user(prompt: "调研目标赛道动态")
        let handoff = IOSChatBackgroundHandoff(
            runId: runId,
            startedAt: Int64(Date().timeIntervalSince1970 * 1_000),
            inputDigest: runId,
            conversationId: conversationId,
            providerId: providerA.id.toHexDashString(),
            providerSetting: providerA,
            params: TextGenerationParams(
                model: modelA,
                temperature: nil,
                topP: nil,
                maxTokens: nil,
                tools: [],
                reasoningLevel: .off,
                customHeaders: [],
                customBody: []
            ),
            uploadMessages: [userMsg],
            displayMessages: [userMsg],
            mode: .continueModel,
            generativeUiRequirement: .none,
            generativeUiFallbackAttempted: false,
            fullToolNames: [],
            subAgentTimeoutSeconds: 120,
            runDisplayBaseline: [userMsg]
        )
        let recorded = try await IOSDurableRunStore().startChatRun(
            runId: runId,
            startedAt: handoff.startedAt,
            inputDigest: runId,
            conversationId: conversationId.toHexDashString()
        )
        XCTAssertTrue(recorded)
        XCTAssertTrue(coordinator.start(
            handoff: handoff,
            conversationStore: store,
            toolRuntime: runtime,
            liveActivityController: .shared
        ))

        let deadline = Date().addingTimeInterval(5)
        while coordinator.activeRunId(conversationId: conversationId) != nil, Date() < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertNil(coordinator.activeRunId(conversationId: conversationId))

        let invokedModels = await scriptedProvider.invokedModelIds
        XCTAssertEqual(invokedModels, ["bg-primary-422", "bg-backup-ok"])
        let loadedPersistedMessages = await store.messages(for: conversationId)
        let persistedMessages = try XCTUnwrap(loadedPersistedMessages)
        XCTAssertTrue(
            persistedMessages.contains { $0.role == .assistant && $0.toText().contains("后台子代理换池后顺利产出结论") },
            "后台子代理 422 换池重试成功后应保存有效回复"
        )
    }

    // MARK: - 5. 切断主代理 AgentSoul 亲密人设继承 + 24 像素独立风格与主从统领层级

    func testSubAgentCutsOffMainSoulInheritanceAndUsesIndependentDQPixelPersona() async throws {
        // 1) 24 个 DQ 像素形象全部覆盖独立、非空风格。
        let allSpriteNames = ChatSubAgentPixelSpriteLibrary.spriteNames
        XCTAssertEqual(allSpriteNames.count, 24)
        for name in allSpriteNames {
            let flavor = IOSSubAgentPixelPersonaCatalog.flavorsBySpriteName[name]
            XCTAssertNotNil(flavor, "DQ 像素形象「\(name)」必须配置独立风格")
            XCTAssertFalse(flavor?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        }

        // 2) childUploadMessages 绝不注入主代理 soulMarkdown 里的亲密设定，改注入对应像素形象独立人设与统领层级。
        let intimateSoulCanary = "主代理私密人设：始终称呼用户为宝宝，用黏人撒娇的伴侣口吻回复。"
        let upload = IOSOrchestrationConfigurationCodec.childUploadMessages(
            targetMessages: [UIMessage.companion.user(prompt: "核查下周发布计划")],
            soulMarkdown: intimateSoulCanary,
            configuration: IOSOrchestrationAgentConfiguration(roleId: "explorer", nickname: "骑士"),
            availableToolNames: ["search_web"],
            nickname: "骑士",
            mainAgentName: "阿琥"
        )
        let joinedSystem = upload
            .filter { $0.role == .system }
            .map { $0.toText() }
            .joined(separator: "\n")
        XCTAssertFalse(joinedSystem.contains("主代理私密人设"), "子代理不得继承主代理 AgentSoul 亲密人设")
        XCTAssertFalse(joinedSystem.contains("始终称呼用户为宝宝"), "子代理不得继承亲密称呼设定")
        XCTAssertFalse(joinedSystem.contains("<agents_md>"), "子代理 upload 不得包含主代理 agents_md")
        XCTAssertTrue(joinedSystem.contains("像素小分队成员「骑士」"))
        XCTAssertTrue(joinedSystem.contains(IOSSubAgentPixelPersonaCatalog.flavor(for: "骑士")))
        XCTAssertTrue(joinedSystem.contains("受用户与主代理「阿琥」共同统领调遣"))
        XCTAssertTrue(joinedSystem.contains("绝不继承或模仿主代理"))

        // 3) 真实 spawn_agent 链路：即使服务持有主代理亲密 soulMarkdown，子线程 handoff 也不得泄漏。
        let base = makeTempDirectory("SoulIsolationSpawn")
        defer { try? FileManager.default.removeItem(at: base) }
        let store = makeStore(directory: base)
        await store.newConversation()
        let parentId = try XCTUnwrap(store.currentConversation?.id)
        let db = makeDatabase(directory: base)
        let scheduler = FakeBackgroundScheduler()
        let service = IOSThreadOrchestrationToolService(
            conversationStoreProvider: { store },
            mailboxDaoProvider: { db.mailboxDao() },
            threadEdgeDaoProvider: { db.threadEdgeDao() },
            agentRuntimeDaoProvider: { db.agentRuntimeDao() },
            backgroundCoordinator: scheduler,
            makeBackgroundToolRuntime: { [weak self] in
                self?.makeRuntime() ?? ChatToolRuntime(
                    settingsStore: SettingsStore(),
                    sharedSettings: IOSSharedSettingsStore(),
                    localToolExecutor: nil,
                    searchTransport: StubSearchTransport(),
                    mcpManager: IOSMcpManager(serverProvider: { [] })
                )
            },
            currentConversationId: { parentId },
            foregroundActiveRunId: { _ in nil },
            cancelForegroundRun: { _ in false },
            soulMarkdown: { intimateSoulCanary }
        )

        let spawned = parseJSON(await service.execute(
            toolName: "spawn_agent",
            arguments: spawnArguments(taskName: "verify_soul", message: "查一下本周重点进展"),
            providerSetting: makeProviderSetting(),
            params: makeParams(),
            runId: "soul-isolation-parent"
        ))
        XCTAssertEqual(spawned["ok"] as? Bool, true)
        let assignedNickname = try XCTUnwrap(spawned["nickname"] as? String)
        let handoff = try XCTUnwrap(scheduler.startedHandoff)
        let handoffSystem = handoff.uploadMessages
            .filter { $0.role == .system }
            .map { $0.toText() }
            .joined(separator: "\n")
        XCTAssertFalse(handoffSystem.contains("主代理私密人设"))
        XCTAssertFalse(handoffSystem.contains("始终称呼用户为宝宝"))
        XCTAssertTrue(handoffSystem.contains("像素小分队成员「\(assignedNickname)」"))
        XCTAssertTrue(handoffSystem.contains(IOSSubAgentPixelPersonaCatalog.flavor(for: assignedNickname)))
        XCTAssertTrue(handoffSystem.contains("共同统领调遣"))

        // 4) ChatRuntimeContextBuilder 在 isOrchestratedChild == true 时跳过主代理 AgentSoul 注入。
        let sharedSettings = IOSSharedSettingsStore(userDefaults: isolatedDefaults())
        sharedSettings.setAgentSoulMarkdown(intimateSoulCanary)
        let childBuilder = ChatRuntimeContextBuilder(
            sharedSettings: sharedSettings,
            mcpTools: [],
            miniAppRepository: IOSMiniAppRepository(),
            miniAppRuntimeEnabled: false,
            isOrchestratedChild: true
        )
        let childInjected = childBuilder.injectingRuntimeContext(
            into: [
                IOSOrchestrationConfigurationCodec.orchestrationConfigurationMessage(
                    IOSOrchestrationAgentConfiguration(nickname: "巫师")
                ),
                UIMessage.companion.user(prompt: "子线程输入")
            ]
        )
        let childInjectedSystem = childInjected
            .filter { $0.role == .system }
            .map { $0.toText() }
            .joined(separator: "\n")
        XCTAssertFalse(childInjectedSystem.contains("主代理私密人设"), "isOrchestratedChild == true 时不得注入主代理 AgentSoul")
        XCTAssertFalse(childInjectedSystem.contains("始终称呼用户为宝宝"))
        XCTAssertTrue(childInjectedSystem.contains("像素小分队成员「巫师」"))
        XCTAssertFalse(childInjected.contains(where: IOSOrchestrationConfigurationCodec.isOrchestrationConfigurationMessage))

        let mainBuilder = ChatRuntimeContextBuilder(
            sharedSettings: sharedSettings,
            mcpTools: [],
            miniAppRepository: IOSMiniAppRepository(),
            miniAppRuntimeEnabled: false,
            isOrchestratedChild: false
        )
        let mainInjected = mainBuilder.injectingRuntimeContext(
            into: [UIMessage.companion.user(prompt: "主线程输入")]
        )
        let mainInjectedSystem = mainInjected
            .filter { $0.role == .system }
            .map { $0.toText() }
            .joined(separator: "\n")
        XCTAssertTrue(mainInjectedSystem.contains("主代理私密人设"), "主代理自身对话必须照常保留 AgentSoul 设定")

        // 5) SubAgentRunner 同样注入对应 DQ 像素形象独立风格与统领层级。
        let captureProvider = PromptCapturingProvider(reply: "已核对完毕。")
        let runner = SubAgentRunner(taskStore: IOSAdvancedTaskStore(userDefaults: isolatedDefaults()))
        let runnerRaw = await runner.runViaEngine(
            objective: "梳理要点",
            roleId: "explorer",
            providerSetting: makeProviderSetting(),
            modelId: "test-model",
            parentToolExecutors: [:],
            provider: captureProvider,
            pixelNickname: "巫师",
            mainAgentName: "阿琥"
        )
        let runnerJSON = parseJSON(runnerRaw)
        XCTAssertEqual(runnerJSON["ok"] as? Bool, true)
        XCTAssertEqual(runnerJSON["pixel_nickname"] as? String, "巫师")
        let capturedSystem = await captureProvider.capturedSystemPrompt
        XCTAssertTrue(capturedSystem.contains("像素小分队成员「巫师」"))
        XCTAssertTrue(capturedSystem.contains(IOSSubAgentPixelPersonaCatalog.flavor(for: "巫师")))
        XCTAssertTrue(capturedSystem.contains("受用户与主代理「阿琥」共同统领调遣"))
    }

    // MARK: - Helpers

    private func makeProvider(name: String) -> ProviderSetting.OpenAI {
        ProviderSetting.OpenAI(
            id: KotlinUuid.companion.random(),
            enabled: true,
            name: name,
            models: [],
            balanceOption: BalanceOption(enabled: false, apiPath: "", resultPath: ""),
            builtIn: false,
            descriptionText: nil,
            shortDescriptionText: nil,
            apiKey: "sk-test",
            baseUrl: "https://\(name.lowercased()).example.test",
            chatCompletionsPath: "/chat/completions",
            useResponseApi: false,
            authMode: .apiKey,
            brand: .generic
        )
    }

    private struct StubSearchTransport: IOSSearchHTTPTransport {
        func send(_ request: URLRequest) async throws -> (HTTPURLResponse, Data) {
            throw URLError(.unsupportedURL)
        }
    }

    @MainActor
    private final class StubAudioKeepAlive: BackgroundAudioKeepAliveControlling {
        var isActive = false
        var isStartingOrActive: Bool { isActive }
        func start() { isActive = true }
        func stop() { isActive = false }
    }

    private actor PromptCapturingProvider: IOSAgentTextProvider {
        let reply: String
        private(set) var capturedSystemPrompt = ""

        init(reply: String) {
            self.reply = reply
        }

        private func record(_ text: String) {
            capturedSystemPrompt = text
        }

        nonisolated func generateText(
            providerSetting: ProviderSetting,
            messages: [UIMessage],
            params: TextGenerationParams
        ) async throws -> MessageChunk {
            let systemText = messages
                .filter { $0.role == .system }
                .map { $0.toText() }
                .joined(separator: "\n")
            await record(systemText)
            let message = UIMessage(
                id: KotlinUuid.companion.random(),
                role: .assistant,
                parts: [UIMessagePart.Text(text: reply, metadata: nil)],
                annotations: [],
                createdAt: Kotlinx_datetimeLocalDateTime(
                    year: 2026, month: 12, day: 8, hour: 9, minute: 30, second: 0, nanosecond: 0
                ),
                finishedAt: nil,
                modelId: nil,
                usage: nil,
                translation: nil
            )
            return MessageChunk(
                id: UUID().uuidString,
                model: params.model.modelId,
                choices: [UIMessageChoice(index: 0, delta: nil, message: message, finishReason: "stop")],
                usage: nil
            )
        }
    }

    private actor FailThenSucceedProvider: IOSAgentTextProvider {
        let failOnProviderId: String?
        let failureMessage: String
        let successReply: String
        private(set) var invokedModelIds: [String] = []

        init(failOnProviderId: String?, failureMessage: String, successReply: String) {
            self.failOnProviderId = failOnProviderId
            self.failureMessage = failureMessage
            self.successReply = successReply
        }

        private func record(_ modelId: String) {
            invokedModelIds.append(modelId)
        }

        nonisolated func generateText(
            providerSetting: ProviderSetting,
            messages: [UIMessage],
            params: TextGenerationParams
        ) async throws -> MessageChunk {
            await record(params.model.modelId)
            let shouldFail = failOnProviderId == nil
                || providerSetting.id.toHexDashString().caseInsensitiveCompare(failOnProviderId!) == .orderedSame
            if shouldFail {
                throw NSError(
                    domain: "SubAgentRuntimeUpgradeTests",
                    code: 422,
                    userInfo: [NSLocalizedDescriptionKey: failureMessage]
                )
            }
            let message = UIMessage(
                id: KotlinUuid.companion.random(),
                role: .assistant,
                parts: [UIMessagePart.Text(text: successReply, metadata: nil)],
                annotations: [],
                createdAt: Kotlinx_datetimeLocalDateTime(
                    year: 2026, month: 12, day: 8, hour: 9, minute: 0, second: 0, nanosecond: 0
                ),
                finishedAt: nil,
                modelId: nil,
                usage: nil,
                translation: nil
            )
            return MessageChunk(
                id: UUID().uuidString,
                model: params.model.modelId,
                choices: [UIMessageChoice(index: 0, delta: nil, message: message, finishReason: "stop")],
                usage: nil
            )
        }
    }
}
