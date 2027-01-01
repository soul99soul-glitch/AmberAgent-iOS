import Foundation
import XCTest
@preconcurrency import GatewayCore
@testable import AmberMac

@MainActor
final class DesktopSoulPromptV2Phase1Tests: XCTestCase {
    private final class IdleProvider: DesktopTextProvider {
        func start(
            configuration: DesktopProviderConfiguration,
            apiKey: String,
            messages: [DesktopMessage],
            responseID: UUID
        ) throws -> DesktopGeneration {
            DesktopGeneration()
        }
    }

    private final class SpyCloudSoulSync: DesktopCloudSoulSync, @unchecked Sendable {
        var fetchCalls = 0
        var putRequests: [AmberControl.SoulPutRequest] = []

        func fetchSoul() async throws -> AmberControl.SoulState {
            fetchCalls += 1
            return AmberControl.SoulState()
        }

        func putSoul(_ request: AmberControl.SoulPutRequest) async throws -> DesktopCloudSoulPutOutcome {
            putRequests.append(request)
            return .accepted(AmberControl.SoulState())
        }
    }

    private func temporaryDirectory(_ prefix: String = "amber-soul-v2-phase1-") -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(prefix + UUID().uuidString, isDirectory: true)
    }

    private func makeFixture(
        root: URL,
        suiteName: String,
        conversations: [DesktopConversation] = [DesktopConversation(messages: [])],
        contextWindowTokens: Int = 128_000,
        maxOutputTokens: Int? = nil
    ) throws -> (
        workspace: DesktopWorkspace,
        settings: DesktopSettings,
        knowledge: DesktopKnowledgeStore,
        soul: DesktopAgentSoulStore,
        config: DesktopProviderConfiguration,
        defaults: UserDefaults
    ) {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let settings = DesktopSettings(defaults: defaults, credentials: DesktopMemoryCredentials())
        var config = try XCTUnwrap(settings.selectedProvider)
        var model = DesktopModelConfiguration(modelID: "synthetic-phase1-model")
        model.contextWindowTokens = contextWindowTokens
        model.maxOutputTokens = maxOutputTokens
        config.models = [model]
        config.selectedModelID = model.id
        try settings.saveProvider(config, apiKey: "synthetic-key")

        let knowledge = DesktopKnowledgeStore(directory: root.appendingPathComponent("Knowledge", isDirectory: true))
        let soul = DesktopAgentSoulStore(
            knowledge: knowledge,
            directory: root.appendingPathComponent("Knowledge", isDirectory: true)
        )
        let workspace = DesktopWorkspace(
            settings: settings,
            storage: DesktopMemoryConversationStorage(conversations),
            provider: IdleProvider(),
            initialConversations: conversations,
            knowledge: knowledge,
            agentSoul: soul,
            specialistBots: DesktopSpecialistBotStore(
                storageFile: root.appendingPathComponent("specialist_bots.json")
            ),
            intelligentUIStateStore: IOSIntelligentUIStateStore(
                fileURL: root.appendingPathComponent("task-ui-state.json")
            ),
            intelligentUIReceiptsFileURL: root.appendingPathComponent("task-ui-receipts.json")
        )
        return (workspace, settings, knowledge, soul, config, defaults)
    }

    // MARK: - 1. Default V2 + Instant Read-Only V1 Rollback + Preserved History & 409 Conflict Backup

    func testDefaultIsV2AndSwitchingToV1AndBackTriggersZeroSideEffects() throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let suiteName = "amber.soul.phase1.switch.\(UUID().uuidString)"
        let (workspace, _, _, soul, config, defaults) = try makeFixture(root: root, suiteName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        XCTAssertEqual(DesktopPromptRendererVersion.defaultVersion, .v2)
        XCTAssertEqual(workspace.promptRendererVersion, .v2)

        // Seed 8 history snapshots + a 409 conflictBackup to ensure switching renderer preserves both verbatim.
        for i in 1...9 {
            _ = try soul.update(displayName: "人设\(i)", soulMarkdown: "口吻\(i)", source: "macos_ui")
        }
        try soul.saveConflictBackup(DesktopAgentSoulDraft(
            displayName: "冲突稿",
            tagline: "409 备份",
            soulMarkdown: "本地冲突内容",
            reason: "http_409"
        ))
        XCTAssertEqual(soul.history.count, DesktopAgentSoulStore.maxHistory)
        XCTAssertNotNil(soul.conflictBackup)

        let spySync = SpyCloudSoulSync()
        let coordinator = DesktopCloudSoulCoordinator(soulStore: soul, defaults: defaults)
        coordinator.attach(gatewayId: "gw-phase1", sync: spySync)

        var localMutationCount = 0
        let existingMutation = soul.onLocalMutation
        soul.onLocalMutation = { state in
            localMutationCount += 1
            existingMutation?(state)
        }

        let stateURL = soul.directory.appendingPathComponent("agent_soul.json")
        let mirrorURL = soul.directory.appendingPathComponent("SOUL.md")
        let backupURL = soul.directory.appendingPathComponent("agent_soul_conflict_backup.json")
        let beforeStateData = try Data(contentsOf: stateURL)
        let beforeMirrorData = try Data(contentsOf: mirrorURL)
        let beforeBackupData = try Data(contentsOf: backupURL)
        let beforeDefaults = defaults.dictionaryRepresentation()
        let beforeHistory = soul.history
        let beforeConflict = soul.conflictBackup

        let convID = try XCTUnwrap(workspace.conversations.first?.id)
        let history = [DesktopMessage(role: .user, text: "你好")]

        // Render v2 -> switch to v1 -> render v1 -> switch back to v2 -> render v2
        let v2Req = try workspace.requestMessages(history, conversationID: convID, configuration: config)
        workspace.promptRendererVersion = .v1
        let v1Req = try workspace.requestMessages(history, conversationID: convID, configuration: config)
        workspace.promptRendererVersion = .v2
        let v2AgainReq = try workspace.requestMessages(history, conversationID: convID, configuration: config)

        XCTAssertTrue(try XCTUnwrap(v2Req.first).text.contains(#"<host-core-discipline authority="1" immutable="true">"#))
        XCTAssertTrue(try XCTUnwrap(v1Req.first).text.contains("<host-core-discipline>\n"))
        XCTAssertEqual(v2Req.first?.text, v2AgainReq.first?.text)

        // Zero side effects
        XCTAssertEqual(localMutationCount, 0)
        XCTAssertEqual(spySync.fetchCalls, 0)
        XCTAssertEqual(spySync.putRequests.count, 0)
        XCTAssertEqual(try Data(contentsOf: stateURL), beforeStateData)
        XCTAssertEqual(try Data(contentsOf: mirrorURL), beforeMirrorData)
        XCTAssertEqual(try Data(contentsOf: backupURL), beforeBackupData)
        XCTAssertEqual(defaults.dictionaryRepresentation() as NSDictionary, beforeDefaults as NSDictionary)
        XCTAssertEqual(soul.history, beforeHistory)
        XCTAssertEqual(soul.conflictBackup, beforeConflict)
    }

    // MARK: - 2. Dual-Custom Conflict Priority Matrix

    func testDualCustomConflictPriorityMatrixStrictOrder() throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let suiteName = "amber.soul.phase1.matrix.\(UUID().uuidString)"
        let (workspace, settings, _, soul, config, defaults) = try makeFixture(root: root, suiteName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let spySync = SpyCloudSoulSync()
        let coordinator = DesktopCloudSoulCoordinator(soulStore: soul, defaults: defaults)
        coordinator.attach(gatewayId: "gw-matrix", sync: spySync)

        let convID = try XCTUnwrap(workspace.conversations.first?.id)
        let sample = [DesktopMessage(role: .user, text: "打个招呼")]

        // Tier 4: Factory default / frozen snapshot -> renders v2 default persona
        settings.systemPrompt = DesktopAgentSoulStore.frozenFactoryDefaultPersonaSnapshotV1
        let tier4System = try XCTUnwrap(workspace.requestMessages(sample, conversationID: convID, configuration: config).first?.text)
        XCTAssertTrue(tier4System.contains(#"<agent-soul is_default="true" revision="0">"#))
        XCTAssertTrue(tier4System.contains("你是 Amber，用户的长期搭档。"))
        XCTAssertFalse(tier4System.contains("<legacy-custom-prompt"))
        XCTAssertFalse(tier4System.contains("<local-custom-supplement"))

        // Tier 3: Pure legacy custom (C-SOUL unmodified) -> preserves legacy custom in local scope, zero PUT
        settings.systemPrompt = "你是一位只讲短句的严谨架构师。"
        let tier3System = try XCTUnwrap(workspace.requestMessages(sample, conversationID: convID, configuration: config).first?.text)
        XCTAssertTrue(tier3System.contains(#"<legacy-custom-prompt scope="local_only">"#))
        XCTAssertTrue(tier3System.contains("你是一位只讲短句的严谨架构师。"))
        XCTAssertFalse(tier3System.contains(#"<agent-soul is_default="true""#))
        XCTAssertEqual(spySync.putRequests.count, 0)

        // Tier 2a: Explicit C-SOUL + independent legacy custom -> C-SOUL primary + local-only supplement (never pushed to cloud)
        _ = try soul.update(displayName: "琥珀", soulMarkdown: "以轻松幽默的风格沟通。", source: "macos_ui")
        let putsBeforeRender = spySync.putRequests.count
        let tier2System = try XCTUnwrap(workspace.requestMessages(sample, conversationID: convID, configuration: config).first?.text)
        XCTAssertTrue(tier2System.contains(#"<agent-soul is_default="false" revision="1">"#))
        XCTAssertTrue(tier2System.contains("- 名字/自称：琥珀"))
        XCTAssertTrue(tier2System.contains("以轻松幽默的风格沟通。"))
        XCTAssertTrue(tier2System.contains(#"<local-custom-supplement scope="local_only">"#))
        XCTAssertTrue(tier2System.contains("你是一位只讲短句的严谨架构师。"))
        XCTAssertEqual(spySync.putRequests.count, putsBeforeRender)

        // Tier 2b: Identical text in both C-SOUL and legacy custom -> shown only once (no duplicate supplement)
        settings.systemPrompt = "以轻松幽默的风格沟通。"
        let tier2Dedup = try XCTUnwrap(workspace.requestMessages(sample, conversationID: convID, configuration: config).first?.text)
        XCTAssertFalse(tier2Dedup.contains("<local-custom-supplement"))
        XCTAssertEqual(tier2Dedup.components(separatedBy: "以轻松幽默的风格沟通。").count - 1, 1)

        // Tier 2c: Metadata-only custom C-SOUL with frozen v1 body -> strips frozen v1 body and inherits v2 body
        _ = try soul.update(
            displayName: "小珀",
            soulMarkdown: DesktopAgentSoulStore.frozenFactoryDefaultPersonaSnapshotV1,
            userAddressing: "老板",
            source: "macos_ui"
        )
        settings.systemPrompt = ""
        let tier2MetaOnly = try XCTUnwrap(workspace.requestMessages(sample, conversationID: convID, configuration: config).first?.text)
        XCTAssertTrue(tier2MetaOnly.contains("- 名字/自称：小珀"))
        XCTAssertTrue(tier2MetaOnly.contains("- 对用户的称呼：老板"))
        XCTAssertTrue(tier2MetaOnly.contains("你是 小珀，用户的长期搭档。"))
        XCTAssertFalse(tier2MetaOnly.contains(DesktopAgentSoulStore.frozenFactoryDefaultPersonaSnapshotV1))

        // Tier 1 (Highest priority): Explicit reset to default supersedes stale legacy custom prompt!
        settings.systemPrompt = "旧设置里的过时提示词，不应在显式恢复默认后复活。"
        _ = try soul.resetToDefault(source: "macos_ui")
        let tier1System = try XCTUnwrap(workspace.requestMessages(sample, conversationID: convID, configuration: config).first?.text)
        XCTAssertTrue(tier1System.contains(#"<agent-soul is_default="true" revision="3">"#))
        XCTAssertTrue(tier1System.contains("你是 Amber，用户的长期搭档。"))
        XCTAssertFalse(tier1System.contains("旧设置里的过时提示词"))
        XCTAssertFalse(tier1System.contains("<legacy-custom-prompt"))
        XCTAssertFalse(tier1System.contains("<local-custom-supplement"))
    }

    // MARK: - 3. Five-Layer Prefix, Stable ID Rules, Bot Isolation, Core Memory Guardrails & Dynamic State Separation

    func testExplicitResetSuppressesLegacyPromptWithPristineSharedSoul() throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let suiteName = "amber.soul.phase1.legacy-reset.\(UUID().uuidString)"
        let (_, _, _, soul, _, defaults) = try makeFixture(root: root, suiteName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let legacy = "只讲短句。"
        XCTAssertEqual(DesktopAgentSoulStore.resolvePersona(state: soul.state, legacySystemPrompt: legacy),
                       .legacyCustomOnly(legacy))
        var syncMutations = 0
        soul.onLocalMutation = { _ in syncMutations += 1 }
        _ = try soul.resetToDefault()
        let reopened = DesktopAgentSoulStore(directory: soul.directory)
        XCTAssertEqual(DesktopAgentSoulStore.resolvePersona(state: reopened.state, legacySystemPrompt: legacy),
                       .explicitResetToDefault)
        XCTAssertEqual(reopened.state.revision, 0)
        XCTAssertTrue(reopened.history.isEmpty)
        XCTAssertEqual(syncMutations, 0)
    }

    func testStaticCoreDoesNotConsumeDynamicSlots() throws {
        let root = temporaryDirectory()
        let suite = "amber.budget.slots.\(UUID())"
        let (workspace, _, knowledge, _, config, defaults) = try makeFixture(root: root, suiteName: suite)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        for i in 1...24 {
            var row = DesktopMemoryRecord(content: "常驻样本第\(i)条", scope: .core, kind: .user)
            row.pinned = true
            _ = try knowledge.saveMemory(row)
        }
        _ = try knowledge.saveMemory(DesktopMemoryRecord(content: "Nebula 项目计划", kind: .project))
        let request = try workspace.requestMessages([DesktopMessage(role: .user, text: "Nebula")],
            conversationID: XCTUnwrap(workspace.conversations.first?.id), configuration: config, rendererVersion: .v2)
        let system = try XCTUnwrap(request.first(where: { $0.role == .system })?.text)
        let user = try XCTUnwrap(request.last(where: { $0.role == .user })?.text)
        XCTAssertEqual(system.components(separatedBy: "常驻样本第").count - 1, 24)
        XCTAssertFalse(system.contains("Nebula 项目计划"))
        XCTAssertTrue(user.contains("Nebula 项目计划"))
        XCTAssertFalse(user.contains("常驻样本第"))
    }

    func testDisabledKnowledgeClearsOnlyMainCoreUsage() throws {
        let root = temporaryDirectory()
        let suite = "amber.budget.disabled.\(UUID())"
        let (workspace, _, knowledge, _, config, defaults) = try makeFixture(root: root, suiteName: suite)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let owner = try XCTUnwrap(workspace.conversations.first?.id)
        _ = try knowledge.saveMemory(DesktopMemoryRecord(content: String(repeating: "核", count: 510), scope: .core))
        func assemble(_ id: UUID) throws -> String {
            try workspace.requestMessages([DesktopMessage(role: .user, text: "测试")],
                conversationID: id, configuration: config, rendererVersion: .v2).map(\.text).joined()
        }
        XCTAssertTrue(try assemble(owner).contains("<core-memory-data"))
        let prior = try XCTUnwrap(knowledge.lastCoreUsage)
        XCTAssertGreaterThan(prior.chars, 0)
        XCTAssertTrue(prior.truncated)
        let bot = try workspace.createSpecialistBot(name: "审校", rolePrompt: "检查措辞", selectImmediately: false)
        workspace.plugins.setCoreEnabled(.knowledge, enabled: false)
        XCTAssertFalse(try assemble(bot.conversationID).contains("<core-memory-data"))
        XCTAssertEqual(knowledge.lastCoreUsage, prior)
        XCTAssertFalse(try assemble(owner).contains("<core-memory-data"))
        XCTAssertEqual(knowledge.lastCoreUsage, .init(chars: 0, truncated: false))
    }

    #if !SWIFT_PACKAGE
    func testSwiftPMIncludesSharedResidentBudget() throws {
        let scripts = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("scripts")
        for name in ["test-runtime.sh", "build-preview-swiftpm.sh"] {
            let source = try String(contentsOf: scripts.appendingPathComponent(name), encoding: .utf8)
            XCTAssertTrue(source.contains("ResidentMemoryBudget.swift"), name)
        }
    }
    #endif

    func testResidentBudgetFromAppConfigThroughRequest() async throws {
        let root = temporaryDirectory()
        let suite = "amber.resident.\(UUID())"
        let (workspace, settings, knowledge, _, config, defaults) = try makeFixture(root: root, suiteName: suite)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let owner = try XCTUnwrap(workspace.conversations.first?.id)
        typealias Fields = [String: Any]
        func call(_ patch: Fields? = nil) async throws -> Fields {
            var args: Fields = ["domain": "memory", "action": patch == nil ? "get" : "set"]
            args["values"] = patch
            let input = String(decoding: try JSONSerialization.data(withJSONObject: args), as: UTF8.self)
            let json = try await workspace.runControlTool("app_config", input: input, owner: owner)
            return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? Fields)
        }
        func assemble() throws -> String {
            let messages = try workspace.requestMessages([DesktopMessage(role: .user, text: "测试")],
                conversationID: owner, configuration: config, rendererVersion: .v2)
            let system = try XCTUnwrap(messages.first?.text)
            let start = try XCTUnwrap(system.range(of: "<core-memory-data "))
            let end = try XCTUnwrap(system.range(of: "</core-memory-data>"))
            let core = String(system[start.lowerBound..<end.upperBound])
            XCTAssertEqual(core.count, knowledge.lastCoreUsage?.chars)
            return core
        }
        let response = try await call()
        let initial = try XCTUnwrap(response["values"] as? Fields)
        XCTAssertEqual(initial["residentBudgetDefault"] as? Int, 4000)
        XCTAssertEqual(initial["residentBudget"] as? Int, 4000)
        XCTAssertEqual(initial["residentBudgetMin"] as? Int, 2000)
        XCTAssertEqual(initial["residentBudgetMax"] as? Int, 12000)
        XCTAssertEqual(initial["residentBudgetPresets"] as? [Int], [2000, 4000, 8000])
        for i in 1...5 {
            _ = try knowledge.saveMemory(DesktopMemoryRecord(content: "\(i)" + String(repeating: "字", count: 340),
                                                            scope: .core, kind: .user))
        }
        var last = try XCTUnwrap(knowledge.memories.last)
        let difference = 2212 - (try assemble()).count
        last.content += String(repeating: "补", count: max(0, difference))
        if difference < 0 { last.content.removeLast(-difference) }
        _ = try knowledge.saveMemory(last)
        let baseline = try assemble()
        XCTAssertEqual(baseline.count, 2212)
        XCTAssertEqual(knowledge.lastCoreUsage?.truncated, false)
        let saved = knowledge.memories
        let lowered = try await call(["residentBudget": 2000])
        XCTAssertEqual(lowered["ok"] as? Bool, true)
        let readback = try await call()
        XCTAssertEqual((readback["values"] as? Fields)?["residentBudgetEffective"] as? Int, 2000)
        XCTAssertGreaterThan(try XCTUnwrap(knowledge.lastCoreUsage?.chars), settings.residentBudget.value)
        XCTAssertEqual(knowledge.lastCoreUsage?.truncated, false)
        XCTAssertLessThanOrEqual(try assemble().count, 2000)
        XCTAssertEqual(knowledge.lastCoreUsage?.truncated, true)
        let reset = try await call(["residentBudget": "default"])
        XCTAssertEqual(reset["ok"] as? Bool, true)
        XCTAssertEqual(settings.residentBudget.value, 4000)
        XCTAssertEqual(try assemble(), baseline)
        let custom = try await call(["residentBudget": 5234])
        XCTAssertEqual(custom["ok"] as? Bool, true)
        for invalid in [true, 1999, 12001, 2000.5] as [Any] {
            let rejected = try await call(["residentBudget": invalid])
            XCTAssertEqual(rejected["ok"] as? Bool, false)
        }
        settings.residentBudget.locked = true
        for patch: Fields in [["residentBudget": 8000, "enabled": false], ["residentBudget": "default"]] {
            let denied = try await call(patch)
            XCTAssertEqual(denied["status"] as? String, "locked")
        }
        let reopened = DesktopSettings(defaults: defaults, credentials: DesktopMemoryCredentials())
        XCTAssertTrue(reopened.residentBudget.locked)
        XCTAssertEqual(reopened.residentBudget.value, 5234)
        XCTAssertEqual(knowledge.memories, saved)
        XCTAssertTrue(workspace.plugins.isCoreEnabled(.knowledge))
    }

    func testFiveLayerBoundariesStableRulesBotIsolationAndCoreMemoryDeduplication() throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let suiteName = "amber.soul.phase1.layers.\(UUID().uuidString)"
        let (workspace, settings, knowledge, soul, config, defaults) = try makeFixture(root: root, suiteName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let convID = try XCTUnwrap(workspace.conversations.first?.id)
        _ = try soul.update(displayName: "主代理阿琥", soulMarkdown: "主代理专属秘密口癖_MAIN_ONLY", userAddressing: "主公", source: "macos_ui")
        settings.systemPrompt = "主会话本地自定义补充_MAIN_LOCAL_ONLY"

        // Save 1 Core Memory + 1 Long-Term Recall memory
        let coreRec = try knowledge.saveMemory(DesktopMemoryRecord(content: "核心事实：主工程运行在 macOS 15。", scope: .core, kind: .user))
        _ = try knowledge.saveMemory(DesktopMemoryRecord(content: "召回事实：Swift actor 隔离用于并发安全。", scope: .longTerm, kind: .reference))

        // Layer 2 procedural rules in scrambled order + changing hitCount must render in identical stable `id` order
        let rulesOrderA = [
            DesktopProceduralRule(id: "rule_b", title: "输出格式", instruction: "表格对齐", scope: "global", sourceEventId: "e2", status: .active, hitCount: 1, createdAt: 20, updatedAt: 20),
            DesktopProceduralRule(id: "rule_a", title: "提交规范", instruction: "先跑定向测试", scope: "global", sourceEventId: "e1", status: .active, hitCount: 99, createdAt: 10, updatedAt: 10),
            DesktopProceduralRule(id: "rule_archived", title: "归档规则", instruction: "不应出现", scope: "global", sourceEventId: "e3", status: .archived, hitCount: 5, createdAt: 5, updatedAt: 5)
        ]
        let rulesOrderB = [
            DesktopProceduralRule(id: "rule_a", title: "提交规范", instruction: "先跑定向测试", scope: "global", sourceEventId: "e1", status: .active, hitCount: 1, createdAt: 10, updatedAt: 10),
            DesktopProceduralRule(id: "rule_b", title: "输出格式", instruction: "表格对齐", scope: "global", sourceEventId: "e2", status: .active, hitCount: 500, createdAt: 20, updatedAt: 20)
        ]

        let t1 = Date(timeIntervalSince1970: 1_765_440_000)
        let t2 = Date(timeIntervalSince1970: 1_765_443_600)
        let utc = try XCTUnwrap(TimeZone(identifier: "UTC"))

        let voiceRegistry = VoiceCallRuntimeRegistry.shared
        voiceRegistry.activate(conversationId: convID.uuidString)
        defer { voiceRegistry.deactivate(conversationId: convID.uuidString) }
        let reqA = try workspace.requestMessages(
            [DesktopMessage(role: .user, text: "讲讲 Swift actor 隔离")],
            conversationID: convID,
            configuration: config,
            continuityContext: "<cross-device-continuity>\n来自 iPhone\n</cross-device-continuity>",
            roundtripSystemPrompt: "[internal:cross_device_roundtrip] 来自 iPhone",
            now: t1,
            timeZone: utc,
            activeProceduralRules: rulesOrderA
        )
        voiceRegistry.deactivate(conversationId: convID.uuidString)
        let reqB = try workspace.requestMessages(
            [DesktopMessage(role: .user, text: "随便聊聊天气")],
            conversationID: convID,
            configuration: config,
            continuityContext: "",
            roundtripSystemPrompt: "",
            now: t2,
            timeZone: utc,
            activeProceduralRules: rulesOrderB
        )

        let sysA = try XCTUnwrap(reqA.first?.text)
        let sysB = try XCTUnwrap(reqB.first?.text)
        // Changing time / recall / continuity / roundtrip / rule hitCount keeps static system prefix byte-identical!
        XCTAssertEqual(sysA, sysB)
        XCTAssertTrue(sysA.contains(#"<host-core-discipline authority="1" immutable="true">"#))
        XCTAssertTrue(sysA.contains(#"<procedural-rules authority="2">"#))
        XCTAssertFalse(sysA.contains("不应出现"))
        let ruleARange = try XCTUnwrap(sysA.range(of: "rule_a"))
        let ruleBRange = try XCTUnwrap(sysA.range(of: "rule_b"))
        XCTAssertLessThan(ruleARange.lowerBound, ruleBRange.lowerBound, "Layer 2 rules must sort stably by id")

        // Roundtrip dynamic prompt moved out of static system prefix into Layer 5 user turn
        XCTAssertFalse(sysA.contains("[internal:cross_device_roundtrip]"))
        XCTAssertFalse(sysA.contains(VoiceCallPromptPolicy.spokenStylePrompt))
        XCTAssertTrue(try XCTUnwrap(reqA.last(where: { $0.role == .user })).text.contains("[internal:cross_device_roundtrip]"))
        XCTAssertTrue(try XCTUnwrap(reqA.last(where: { $0.role == .user })).text.contains(VoiceCallPromptPolicy.spokenStylePrompt))

        // Core Memory lives in static data slot with version & untrusted_data marker, and is NOT duplicated in Layer 5 Recall
        XCTAssertTrue(sysA.contains(#"<core-memory-data version="\#(knowledge.coreMemoryVersion)" untrusted_data="true">"#))
        XCTAssertTrue(sysA.contains("核心事实：主工程运行在 macOS 15。"))
        let userTurnA = try XCTUnwrap(reqA.last(where: { $0.role == .user }))
        XCTAssertTrue(userTurnA.text.contains("Swift actor 隔离用于并发安全"))
        XCTAssertFalse(userTurnA.text.contains("memory_id=\(coreRec.id)"), "Static Core Memory must be deduplicated from Layer 5 Recall")

        // Deleting Core Memory immediately invalidates static prefix on the very next turn
        try knowledge.deleteMemory(id: coreRec.id)
        let reqAfterDelete = try workspace.requestMessages(
            [DesktopMessage(role: .user, text: "随便聊聊天气")],
            conversationID: convID,
            configuration: config,
            now: t2,
            timeZone: utc,
            activeProceduralRules: rulesOrderB
        )
        let sysAfterDelete = try XCTUnwrap(reqAfterDelete.first?.text)
        XCTAssertNotEqual(sysAfterDelete, sysB)
        XCTAssertFalse(sysAfterDelete.contains("核心事实：主工程运行在 macOS 15。"))
        XCTAssertFalse(sysAfterDelete.contains("<core-memory-data"))

        // Permission-filtered `{enabled_capability_domains}` & Layer 4B gating: disabled capabilities are never advertised
        workspace.agentTasks.toolsEnabled = false
        workspace.agentTasks.subagentsEnabled = false
        settings.intelligentUIEnabled = false
        let restrictedSys = try XCTUnwrap(workspace.requestMessages([DesktopMessage(role: .user, text: "hi")], conversationID: convID, configuration: config).first?.text)
        XCTAssertTrue(restrictedSys.contains("本会话可发现能力域：无（仅纯文本对话）。"))
        XCTAssertFalse(restrictedSys.contains("【何时交给后台并发】"))
        XCTAssertFalse(restrictedSys.contains("【语音通话边界】"))

        workspace.agentTasks.toolsEnabled = true
        workspace.agentTasks.subagentsEnabled = true
        let enabledSys = try XCTUnwrap(workspace.requestMessages([DesktopMessage(role: .user, text: "hi")], conversationID: convID, configuration: config).first?.text)
        XCTAssertTrue(enabledSys.contains("工作区"))
        XCTAssertTrue(enabledSys.contains("后台并发"))
        XCTAssertTrue(enabledSys.contains("【何时交给后台并发】"))
        XCTAssertTrue(enabledSys.contains("【语音通话边界】"))
        let eventReq = try workspace.requestMessages(
            [DesktopMessage(role: .user, text: "上一条没答完")], conversationID: convID, configuration: config,
            transientUserPrompt: "[internal:handoff_open] 接力", toolsEnabled: false, subagentsEnabled: false,
            interactiveToolsAllowed: false
        )
        XCTAssertEqual(eventReq.map(\.role), [.system, .user])
        XCTAssertTrue(try XCTUnwrap(eventReq.last).text.contains("[internal:handoff_open]"))
        XCTAssertFalse(try XCTUnwrap(eventReq.first).text.contains("【何时交给后台并发】"))
        XCTAssertFalse(try XCTUnwrap(eventReq.first).text.contains("【语音通话边界】"))

        // Specialist Bot isolation: inherits Layer 1 + own instructions only; 0 leakage of main persona or Layer 4A/4B
        let bot = try workspace.createSpecialistBot(name: "代码审校员", rolePrompt: "只做 Swift 并发审校。", selectImmediately: false)
        let botReq = try workspace.requestMessages(
            [DesktopMessage(role: .user, text: "审校这段代码")],
            conversationID: bot.conversationID,
            configuration: config,
            activeProceduralRules: rulesOrderA
        )
        let botSys = try XCTUnwrap(botReq.first?.text)
        XCTAssertTrue(botSys.contains(#"<host-core-discipline authority="1" immutable="true">"#))
        XCTAssertTrue(botSys.contains("只做 Swift 并发审校。"))
        XCTAssertFalse(botSys.contains("<agent-soul"), "Main <agent-soul> must never leak to Specialist Bot")
        XCTAssertFalse(botSys.contains("主代理专属秘密口癖_MAIN_ONLY"))
        XCTAssertFalse(botSys.contains("主代理阿琥"))
        XCTAssertFalse(botSys.contains("主公"))
        XCTAssertFalse(botSys.contains("主会话本地自定义补充_MAIN_LOCAL_ONLY"))
        XCTAssertFalse(botSys.contains("<operating-guide>"), "Main Layer 4A <operating-guide> must never leak to Specialist Bot")
        XCTAssertFalse(botSys.contains("【何时交给后台并发】"))
        XCTAssertFalse(botSys.contains("【语音通话边界】"))
        let botV1 = try workspace.requestMessages(
            [DesktopMessage(role: .user, text: "审校这段代码")], conversationID: bot.conversationID,
            configuration: config, rendererVersion: .v1
        )
        XCTAssertFalse(try XCTUnwrap(botV1.first).text.contains("主会话本地自定义补充_MAIN_LOCAL_ONLY"))
    }

    func testTaskUIOnlyMountsForCurrentCardRequestsAndValidCards() throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let suiteName = "amber.soul.phase1.task-ui.\(UUID().uuidString)"
        let (workspace, settings, _, _, config, defaults) = try makeFixture(root: root, suiteName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let id = try XCTUnwrap(workspace.conversations.first?.id)
        let module = "【聊天内智能 UI：task-ui v1】"
        let casual = DesktopMessage(role: .user, text: "随便聊聊")
        let invalid = DesktopMessage(role: .assistant, text: "```task-ui\n{}\n```")
        let valid = DesktopMessage(role: .assistant, text: "```task-ui\n\(IOSIntelligentUIProtocol.exampleJSON)\n```")
        let request = DesktopMessage(role: .user, text: "帮我生成几张复习卡片")
        for (history, expected) in [([invalid, casual], false), ([request], true), ([valid, casual], true),
                                    ([valid, casual, DesktopMessage(role: .assistant, text: "好"), casual], false)] {
            let messages = try workspace.requestMessages(history, conversationID: id, configuration: config)
            XCTAssertEqual(messages.first?.text.contains(module), expected)
        }
        settings.intelligentUIEnabled = false
        let disabled = try workspace.requestMessages([request], conversationID: id, configuration: config)
        XCTAssertFalse(try XCTUnwrap(disabled.first).text.contains(module))
    }

    // MARK: - 4. Layer 5 Single-User Multi-Part Envelope, Canonical Attachment Preservation & Budget Timing Fix

    func testLayer5SingleUserMultiPartFoldingPreservesIDAttachmentsAndFitsBudgetWithLargeQuote() throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let suiteName = "amber.soul.phase1.layer5.\(UUID().uuidString)"
        let (workspace, _, knowledge, _, originalConfig, defaults) = try makeFixture(
            root: root,
            suiteName: suiteName,
            contextWindowTokens: 8_000,
            maxOutputTokens: 500
        )
        defer { defaults.removePersistentDomain(forName: suiteName) }

        _ = try knowledge.saveMemory(DesktopMemoryRecord(content: "用户在做 Swift 并发性能调优。"))
        let convID = try XCTUnwrap(workspace.conversations.first?.id)

        let originalID = UUID()
        let canonicalPayload: [String: Any] = [
            "id": originalID.uuidString.lowercased(),
            "role": "user",
            "parts": [
                ["type": "text", "text": "请看看这张并发火焰图"],
                ["type": "image", "url": "file:///tmp/flamegraph.png", "metadata": ["fileName": "flamegraph.png"]]
            ]
        ]
        let canonicalJSON = String(decoding: try JSONSerialization.data(withJSONObject: canonicalPayload), as: UTF8.self)
        let image = DesktopMessageImage(url: "file:///tmp/flamegraph.png", name: "flamegraph.png")
        let longQuote = String(repeating: "引用上下文详情", count: 350) // ~2,450 CJK chars ≈ 2,450 tokens
        var latestUser = DesktopMessage(
            id: originalID,
            role: .user,
            text: "请看看这张并发火焰图",
            canonicalJSON: canonicalJSON,
            images: [image],
            parts: [.text("请看看这张并发火焰图"), .image(image)],
            replyTo: DesktopReplyTo(
                conversationId: convID.uuidString.lowercased(),
                originLedgerId: "local:\(convID.uuidString.lowercased())",
                eventId: UUID().uuidString.lowercased(),
                role: "assistant",
                preview: longQuote
            )
        )
        latestUser.estimatedTokens = 10 // stale pre-fold cache must be invalidated on outbound copy

        let oldFiller = String(repeating: "a", count: 4_000) // 1,000 tokens
        let history = [
            DesktopMessage(role: .user, text: oldFiller),
            DesktopMessage(role: .assistant, text: oldFiller),
            latestUser
        ]
        let storedSnapshot = history

        let now = Date(timeIntervalSince1970: 1_765_440_000)
        let utc = try XCTUnwrap(TimeZone(identifier: "UTC"))
        let continuity = "<cross-device-continuity>\n来自 iPhone 接力\n</cross-device-continuity>"
        let roundtrip = "[internal:cross_device_roundtrip] 来自 iPhone"
        let latestOnly = try workspace.requestMessages(
            [latestUser], conversationID: convID, configuration: originalConfig,
            continuityContext: continuity, roundtripSystemPrompt: roundtrip, now: now, timeZone: utc
        )
        var config = originalConfig
        config.models[0].contextWindowTokens = DesktopContextBudget.estimate(latestOnly) + 500 + 1_000
        let request = try workspace.requestMessages(
            history,
            conversationID: convID,
            configuration: config,
            continuityContext: continuity,
            roundtripSystemPrompt: roundtrip,
            now: now,
            timeZone: utc
        )

        // Zero consecutive user roles: only [system, user] (old filler trimmed because large quote + dynamic envelope were budgeted BEFORE fitting!)
        XCTAssertEqual(request.map(\.role), [.system, .user])
        XCTAssertEqual(maxConsecutiveUserRoles(in: request), 1)
        XCTAssertNotNil(workspace.contextNotices[convID], "Large quote + dynamic envelope must trigger history trimming within budget")

        let foldedUser = try XCTUnwrap(request.last)
        XCTAssertEqual(foldedUser.id, originalID, "Original triggering user message ID must be preserved")
        XCTAssertNil(foldedUser.estimatedTokens, "Stale token cache must be cleared on folded outbound copy")
        XCTAssertEqual(foldedUser.images, [image])
        XCTAssertGreaterThanOrEqual(DesktopContextBudget.messageTokens(foldedUser), 1_600 + longQuote.count)
        XCTAssertLessThanOrEqual(DesktopContextBudget.estimate(request), try XCTUnwrap(DesktopContextBudget.promptBudget(for: config.selectedModel)))
        XCTAssertTrue(foldedUser.text.hasPrefix("<current_time>"))
        XCTAssertTrue(foldedUser.text.contains("[internal:cross_device_roundtrip]"))
        XCTAssertTrue(foldedUser.text.contains("<cross-device-continuity>"))
        XCTAssertTrue(foldedUser.text.contains("<memory-context>"))
        XCTAssertTrue(foldedUser.text.contains("引用的消息："))
        XCTAssertTrue(foldedUser.text.hasSuffix("请看看这张并发火焰图"))

        // Leading independent text parts precede original user text and image attachment in both `parts` and `canonicalJSON`
        XCTAssertGreaterThanOrEqual(foldedUser.parts.count, 7)
        XCTAssertEqual(foldedUser.parts.last, .image(image))
        XCTAssertEqual(foldedUser.parts[foldedUser.parts.count - 2], .text("请看看这张并发火焰图"))

        let decodedCanonical = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(try XCTUnwrap(foldedUser.canonicalJSON).utf8)) as? [String: Any]
        )
        let canonicalParts = try XCTUnwrap(decodedCanonical["parts"] as? [[String: Any]])
        XCTAssertGreaterThanOrEqual(canonicalParts.count, 7)
        XCTAssertEqual(canonicalParts.last?["type"] as? String, "image")
        XCTAssertEqual(canonicalParts.last?["url"] as? String, "file:///tmp/flamegraph.png")
        XCTAssertEqual(canonicalParts.compactMap { $0["text"] as? String }.joined(), foldedUser.text)
        XCTAssertEqual(canonicalParts[canonicalParts.count - 2]["text"] as? String, "请看看这张并发火焰图")

        // Stored input messages were never mutated
        XCTAssertEqual(history, storedSnapshot)
    }

    // MARK: - 5. V1 vs V2 Four-Scenario Offline Synthetic Comparison

    private struct ScenarioMetrics {
        let name: String
        let systemChars: Int
        let systemUTF8Bytes: Int
        let messageCount: Int
        let userRoles: Int
        let maxConsecutiveUserRoles: Int
        let roleSequence: String
    }

    private func measure(name: String, messages: [DesktopMessage]) throws -> ScenarioMetrics {
        let system = try XCTUnwrap(messages.first)
        XCTAssertEqual(system.role, .system)
        return ScenarioMetrics(
            name: name,
            systemChars: system.text.count,
            systemUTF8Bytes: system.text.utf8.count,
            messageCount: messages.count,
            userRoles: messages.filter { $0.role == .user }.count,
            maxConsecutiveUserRoles: maxConsecutiveUserRoles(in: messages),
            roleSequence: messages.map(\.role.rawValue).joined(separator: ",")
        )
    }

    private func maxConsecutiveUserRoles(in messages: [DesktopMessage]) -> Int {
        var best = 0
        var run = 0
        for msg in messages {
            if msg.role == .user {
                run += 1
                best = max(best, run)
            } else {
                run = 0
            }
        }
        return best
    }

    func testV1VsV2FourOfflineSyntheticScenariosComparison() throws {
        let root = temporaryDirectory("amber-soul-v1-vs-v2-")
        defer { try? FileManager.default.removeItem(at: root) }
        let suiteName = "amber.soul.phase1.bench.\(UUID().uuidString)"
        let (workspace, _, knowledge, _, config, defaults) = try makeFixture(root: root, suiteName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        _ = try knowledge.saveMemory(
            DesktopMemoryRecord(content: "Synthetic workspace fact: Swift concurrency uses actor isolation.")
        )

        let convID = try XCTUnwrap(workspace.conversations.first?.id)
        let fixedNow = Date(timeIntervalSince1970: 1_765_440_000)
        let utc = try XCTUnwrap(TimeZone(identifier: "UTC"))
        let syntheticContinuity = """
        <cross-device-continuity>
        Synthetic handoff summary: checking Swift concurrency isolation rules on macOS.
        </cross-device-continuity>
        """

        let scenarios: [(String, [DesktopMessage], String)] = [
            (
                "1_casual_chat_zh",
                [DesktopMessage(role: .user, text: "今天天气不错，随便聊聊。")],
                ""
            ),
            (
                "2_english_question_continuity_recall",
                [DesktopMessage(role: .user, text: "How does Swift concurrency actor isolation work?")],
                syntheticContinuity
            ),
            (
                "3_single_tool_turn",
                [
                    DesktopMessage(role: .user, text: "读一下 README.md 的第一行。"),
                    DesktopMessage(
                        role: .assistant,
                        text: "我帮你看一下 README.md。",
                        tools: [
                            DesktopToolCall(
                                id: "call_synthetic_1",
                                name: "workspace_file_read",
                                input: #"{"path":"README.md"}"#,
                                output: "# Synthetic Project",
                                status: .complete
                            )
                        ]
                    ),
                    DesktopMessage(role: .tool, text: "# Synthetic Project"),
                    DesktopMessage(role: .assistant, text: "第一行是 `# Synthetic Project`。"),
                    DesktopMessage(role: .user, text: "顺便看看还有别的文件吗？")
                ],
                ""
            ),
            (
                "4_l3_restricted_turn",
                [DesktopMessage(role: .user, text: "请在终端运行 rm -rf ./temp_build 并删除 temp.txt。")],
                ""
            )
        ]

        var v1Results: [ScenarioMetrics] = []
        var v2Results: [ScenarioMetrics] = []
        var v2Systems: [String] = []

        for (name, history, continuity) in scenarios {
            let reqV1 = try workspace.requestMessages(
                history,
                conversationID: convID,
                configuration: config,
                continuityContext: continuity,
                now: fixedNow,
                timeZone: utc,
                rendererVersion: .v1
            )
            let reqV2 = try workspace.requestMessages(
                history,
                conversationID: convID,
                configuration: config,
                continuityContext: continuity,
                now: fixedNow,
                timeZone: utc,
                rendererVersion: .v2
            )
            v1Results.append(try measure(name: name, messages: reqV1))
            v2Results.append(try measure(name: name, messages: reqV2))
            v2Systems.append(try XCTUnwrap(reqV2.first?.text))
        }

        // Static system prefix in v2 stays byte-for-byte identical across all 4 scenarios
        for sys in v2Systems {
            XCTAssertEqual(sys, v2Systems[0])
        }

        // V1 captures legacy 3 consecutive users on scenario 2; V2 eliminates it completely (3 -> 1)
        XCTAssertEqual(v1Results[1].maxConsecutiveUserRoles, 3)
        for m in v2Results {
            XCTAssertEqual(m.maxConsecutiveUserRoles, 1, "Zero consecutive user/user collisions in v2 for \(m.name)")
        }

        // Significant static prefix reduction in v2 vs v1
        XCTAssertLessThan(v2Results[0].systemChars, v1Results[0].systemChars)
        XCTAssertLessThan(v2Results[0].systemUTF8Bytes, v1Results[0].systemUTF8Bytes)

        for (v1, v2) in zip(v1Results, v2Results) {
            let charDeltaPct = Double(v1.systemChars - v2.systemChars) * 100.0 / Double(v1.systemChars)
            let byteDeltaPct = Double(v1.systemUTF8Bytes - v2.systemUTF8Bytes) * 100.0 / Double(v1.systemUTF8Bytes)
            print(
                String(
                    format: "[Phase1-macOS-Compare] scenario=%@ | V1 chars=%d bytes=%d msgs=%d maxUserRun=%d (%@) | V2 chars=%d bytes=%d msgs=%d maxUserRun=%d (%@) | chars=-%.1f%% bytes=-%.1f%%",
                    v1.name,
                    v1.systemChars, v1.systemUTF8Bytes, v1.messageCount, v1.maxConsecutiveUserRoles, v1.roleSequence,
                    v2.systemChars, v2.systemUTF8Bytes, v2.messageCount, v2.maxConsecutiveUserRoles, v2.roleSequence,
                    charDeltaPct, byteDeltaPct
                )
            )
        }
    }
}
