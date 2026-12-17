import XCTest
@preconcurrency import Shared
@testable import iosApp

@MainActor
final class ChatRuntimeContextBuilderTests: XCTestCase {
    func testWorkspaceArtifactsIndexInjectsTopFiveBoundedAndEscaped() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ContextBuilderArtifacts-\(UUID().uuidString)")
        let suite = "ContextBuilderArtifacts-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }

        let workspace = IOSWorkspaceStore(baseDirectory: root.appendingPathComponent("ws", isDirectory: true))
        for idx in 1...6 {
            try workspace.saveArtifact(
                title: idx == 6 ? "Newest <script> & \"Quote\"" : "Artifact \(idx)",
                content: "Long artifact body #\(idx) " + String(repeating: "abc ", count: 40),
                type: .note,
                sourceKind: "chat",
                now: Date(timeIntervalSince1970: 1_700_000_000 + Double(idx * 10))
            )
        }

        let index = try XCTUnwrap(workspace.recentArtifactsPromptIndex(limit: 5, maxChars: 600))
        XCTAssertLessThanOrEqual(index.count, 600)
        XCTAssertTrue(index.hasPrefix("<untrusted_workspace_artifacts"))
        XCTAssertTrue(index.hasSuffix("</untrusted_workspace_artifacts>"))
        XCTAssertTrue(index.contains("Newest &lt;script&gt; &amp; &quot;Quote&quot;"))
        XCTAssertFalse(index.contains("<script>"))
        XCTAssertTrue(index.contains("Artifact 5"))
        XCTAssertTrue(index.contains("Artifact 2"))
        XCTAssertFalse(index.contains("Artifact 1:"))

        var credentials: [String: String] = [:]
        let settings = IOSSharedSettingsStore(
            userDefaults: defaults,
            loadCredential: { credentials[$0] },
            storeCredential: { credentials[$0] = $1; return true },
            deleteCredential: { credentials.removeValue(forKey: $0); return true }
        )
        let miniApps = IOSMiniAppRepository(baseDirectory: root, seedOnMissingStore: false)
        let builder = ChatRuntimeContextBuilder(
            sharedSettings: settings,
            mcpTools: [],
            miniAppRepository: miniApps,
            miniAppRuntimeEnabled: false,
            workspaceStore: workspace
        )

        let prepared = builder.injectingRuntimeContext(into: [UIMessage.companion.user(prompt: "hi")])
        let systemText = prepared.filter { $0.role == MessageRole.system }.map { $0.toText() }.joined(separator: "\n")
        XCTAssertTrue(systemText.contains("<untrusted_workspace_artifacts"))
        XCTAssertTrue(systemText.contains("Newest &lt;script&gt; &amp; &quot;Quote&quot;"))
    }

    func testWorkspaceArtifactsIndexOmittedWhenHubIsolatedOrWorkspaceDisabled() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ContextBuilderIsolated-\(UUID().uuidString)")
        let suite = "ContextBuilderIsolated-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let hubs = AmberHubStore.shared
        let oldHubs = hubs.hubs
        defer {
            hubs.hubs = oldHubs
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }

        let workspace = IOSWorkspaceStore(baseDirectory: root.appendingPathComponent("ws", isDirectory: true))
        try workspace.saveArtifact(title: "Secret Plan", content: "Confidential body", type: .note, sourceKind: "chat")

        var credentials: [String: String] = [:]
        let settings = IOSSharedSettingsStore(
            userDefaults: defaults,
            loadCredential: { credentials[$0] },
            storeCredential: { credentials[$0] = $1; return true },
            deleteCredential: { credentials.removeValue(forKey: $0); return true }
        )
        let miniApps = IOSMiniAppRepository(baseDirectory: root, seedOnMissingStore: false)
        let isolatedConvId = UUID().uuidString
        hubs.hubs.append(AmberHubItem(title: "Isolated", memoryPolicy: .hubIsolated, conversationIds: [isolatedConvId]))

        let isolatedBuilder = ChatRuntimeContextBuilder(
            sharedSettings: settings,
            mcpTools: [],
            miniAppRepository: miniApps,
            miniAppRuntimeEnabled: false,
            workspaceStore: workspace,
            conversationId: isolatedConvId
        )
        let isolatedPrepared = isolatedBuilder.injectingRuntimeContext(into: [UIMessage.companion.user(prompt: "hi")])
        let isolatedText = isolatedPrepared.filter { $0.role == MessageRole.system }.map { $0.toText() }.joined(separator: "\n")
        XCTAssertFalse(isolatedText.contains("<untrusted_workspace_artifacts"))

        let emptyWorkspace = IOSWorkspaceStore(baseDirectory: root.appendingPathComponent("empty-ws", isDirectory: true))
        let emptyBuilder = ChatRuntimeContextBuilder(
            sharedSettings: settings,
            mcpTools: [],
            miniAppRepository: miniApps,
            miniAppRuntimeEnabled: false,
            workspaceStore: emptyWorkspace
        )
        let emptyPrepared = emptyBuilder.injectingRuntimeContext(into: [UIMessage.companion.user(prompt: "hi")])
        let emptyText = emptyPrepared.filter { $0.role == MessageRole.system }.map { $0.toText() }.joined(separator: "\n")
        XCTAssertFalse(emptyText.contains("<untrusted_workspace_artifacts"))
    }

    func testPhase1DefaultRendererVersionAndSoulDecoupling() throws {
        XCTAssertEqual(SoulPromptV2Catalog.shared.DEFAULT_PROMPT_RENDERER_VERSION, PromptRendererVersion.v2)
        XCTAssertEqual(SoulPromptV2Catalog.shared.MANIFEST_REVISION, "2026-12-11.1")

        let suite = "Phase1SoulDecoupling-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        var credentials: [String: String] = [:]
        let settings = IOSSharedSettingsStore(
            userDefaults: defaults,
            loadCredential: { credentials[$0] },
            storeCredential: { credentials[$0] = $1; return true },
            deleteCredential: { credentials.removeValue(forKey: $0); return true }
        )
        let soulStore = AgentSoulStore(userDefaults: defaults, notePoster: { _ in })

        // 1. Specialist Bot reads standalone execution discipline constant (V1 rollback + V2 default).
        let botStore = SpecialistBotStore(storageURL: nil, userDefaults: defaults)
        let bot = try botStore.create(
            name: "架构审校员",
            instructions: "仅输出严格客观的架构问题。"
        )
        let specialistV1 = ChatRuntimeContextBuilder.resolvedSoulMarkdown(
            sharedSettings: settings,
            soulStore: soulStore,
            specialistBot: bot,
            promptRendererVersion: .v1
        )
        let expectedV1Rules = SettingsKt.DEFAULT_AGENT_SOUL_MARKDOWN
            .replacingOccurrences(of: "You are Amber, a personal agent on the user's device.\n\n", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertTrue(specialistV1.hasPrefix(expectedV1Rules))
        XCTAssertFalse(specialistV1.contains("You are Amber"))
        XCTAssertTrue(specialistV1.contains("Read before writing."))

        let specialistV2 = ChatRuntimeContextBuilder.resolvedSoulMarkdown(
            sharedSettings: settings,
            soulStore: soulStore,
            specialistBot: bot,
            promptRendererVersion: .v2
        )
        XCTAssertTrue(specialistV2.hasPrefix("<host-core-discipline authority=\"1\" immutable=\"true\">"))
        XCTAssertTrue(specialistV2.contains("架构审校员"))
        XCTAssertFalse(specialistV2.contains("<operating-guide>"))

        // 2. Display name substitution supports both {display_name} template and v1 English defaults.
        _ = soulStore.update(displayName: "赵大哥", tagline: "豪爽直率", soulPrompt: "", summary: "rename")
        settings.setAgentSoulMarkdown(SettingsKt.DEFAULT_AGENT_SOUL_MARKDOWN)
        let v1Renamed = ChatRuntimeContextBuilder.resolvedSoulMarkdown(
            sharedSettings: settings,
            soulStore: soulStore,
            promptRendererVersion: .v1
        )
        XCTAssertTrue(v1Renamed.contains("You are 赵大哥, a personal agent on the user's device."))
        XCTAssertFalse(v1Renamed.contains("You are Amber, a personal agent on the user's device."))

        settings.setAgentSoulMarkdown(SoulPromptV2Catalog.shared.DEFAULT_PERSONA_SOUL)
        let v2TemplateRenamed = ChatRuntimeContextBuilder.resolvedSoulMarkdown(
            sharedSettings: settings,
            soulStore: soulStore,
            promptRendererVersion: .v1
        )
        XCTAssertTrue(v2TemplateRenamed.contains("你是 赵大哥，用户的长期搭档。"))
        XCTAssertFalse(v2TemplateRenamed.contains("{display_name}"))

        // 3. Read-only factory default resolution matches historical snapshots without mutating settings or store.
        let frozen20260901 = " \r\n" + SettingsKt.DEFAULT_AGENT_SOUL_MARKDOWN_20260901.replacingOccurrences(of: "\n", with: "\r\n") + "\r\n "
        settings.setAgentSoulMarkdown(frozen20260901)
        let syncedBefore = soulStore.syncedRevision
        let updatedAtBefore = soulStore.updatedAtMs
        let pendingPushBefore = soulStore.pendingPush
        let resolvedDefault = ChatRuntimeContextBuilder.resolveReadOnlyCustomSoul(
            sharedSettings: settings,
            soulStore: soulStore
        )
        XCTAssertEqual(resolvedDefault, "")
        XCTAssertEqual(soulStore.syncedRevision, syncedBefore)
        XCTAssertEqual(soulStore.updatedAtMs, updatedAtBefore)
        XCTAssertEqual(soulStore.pendingPush, pendingPushBefore)
        XCTAssertEqual(settings.agentRuntime.agentSoulMarkdown, frozen20260901)

        // Single-character edit must be classified as custom.
        let oneCharEdited = SettingsKt.DEFAULT_AGENT_SOUL_MARKDOWN.trimmingCharacters(in: .whitespacesAndNewlines) + "!"
        settings.setAgentSoulMarkdown(oneCharEdited)
        let resolvedCustom = ChatRuntimeContextBuilder.resolveReadOnlyCustomSoul(
            sharedSettings: settings,
            soulStore: soulStore
        )
        XCTAssertEqual(resolvedCustom, oneCharEdited)
    }

    func testPhase1FiveLayerIsolationDynamicEnvelopeRuleIdStabilityAndReadOnlyRollback() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Phase1V2Full-\(UUID().uuidString)")
        let suite = "Phase1V2Full-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let hubs = AmberHubStore.shared
        let oldHubs = hubs.hubs
        defer {
            hubs.hubs = oldHubs
            IOSPromptRendererSettings.resetToDefault(defaults: defaults)
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }

        var credentials: [String: String] = [:]
        let settings = IOSSharedSettingsStore(
            userDefaults: defaults,
            loadCredential: { credentials[$0] },
            storeCredential: { credentials[$0] = $1; return true },
            deleteCredential: { credentials.removeValue(forKey: $0); return true }
        )
        let miniApps = IOSMiniAppRepository(baseDirectory: root, seedOnMissingStore: false)
        let workspace = IOSWorkspaceStore(baseDirectory: root.appendingPathComponent("ws", isDirectory: true))
        let soulStore = AgentSoulStore(userDefaults: defaults, notePoster: { _ in })
        var mutationCallbacks = 0
        soulStore.localMutationHandler = { _, _ in mutationCallbacks += 1 }
        let ruleStore = IOSProceduralRuleStore(storageURL: nil)
        let botStore = SpecialistBotStore(storageURL: nil, userDefaults: defaults)

        // 1. Procedural rules sorted deterministically by `id` even after repeated recordHit mutations.
        let ruleZ = IOSProceduralRule(id: "rule_z", title: "Z", instruction: "Rule Z", scope: "global", status: .active, hitCount: 0, createdAt: 100, updatedAt: 100)
        let ruleA = IOSProceduralRule(id: "rule_a", title: "A", instruction: "Rule A", scope: "conversation:conv-1", status: .active, hitCount: 0, createdAt: 200, updatedAt: 200)
        ruleStore.replaceAllForTesting([ruleZ, ruleA])
        let firstRules = ruleStore.selectActiveForInjection(conversationId: "conv-1", recordHit: true)
        let secondRules = ruleStore.selectActiveForInjection(conversationId: "conv-1", recordHit: true)
        XCTAssertEqual(firstRules.map(\.id), ["rule_a", "rule_z"])
        XCTAssertEqual(secondRules.map(\.id), ["rule_a", "rule_z"])

        // 2. Dual-custom conflict priority matrix & 64k non-truncation & read-only V1/V2 switch.
        let legacy64k = "LEGACY_CUSTOM_" + String(repeating: "X", count: 50_000)
        settings.setAgentSoulMarkdown(legacy64k)
        let localOnlyStore = AgentSoulStore(userDefaults: defaults, settingsStore: settings)
        XCTAssertTrue(localOnlyStore.isDefault)
        XCTAssertEqual(localOnlyStore.makeCloudPutRequest().soulMarkdown, "")
        XCTAssertTrue(localOnlyStore.resetToDefault())
        XCTAssertFalse(localOnlyStore.pendingPush)
        XCTAssertTrue(localOnlyStore.snapshots.isEmpty)
        XCTAssertEqual(settings.agentRuntime.agentSoulMarkdown, legacy64k)
        _ = soulStore.update(displayName: "赵大哥", tagline: "豪爽直率", soulPrompt: "自称赵大哥。", summary: "custom")
        let backupDraft = AgentSoulDraft(displayName: "旧备份", soulPrompt: "backup")
        soulStore.saveConflictBackup(backupDraft)
        let snapshotsBefore = soulStore.snapshots
        let mutationsBefore = mutationCallbacks
        let revBefore = soulStore.syncedRevision

        IOSPromptRendererSettings.setVersion(.v1, defaults: defaults)
        XCTAssertEqual(IOSPromptRendererSettings.currentVersion(defaults: defaults), .v1)
        IOSPromptRendererSettings.setVersion(.v2, defaults: defaults)
        XCTAssertEqual(IOSPromptRendererSettings.currentVersion(defaults: defaults), .v2)

        let dualResolved = ChatRuntimeContextBuilder.resolveMainPersonaV2(sharedSettings: settings, soulStore: soulStore)
        XCTAssertTrue(dualResolved.hasLocalLegacySupplement)
        XCTAssertTrue(dualResolved.soulBlock.contains("赵大哥"))
        XCTAssertTrue(dualResolved.soulBlock.contains(legacy64k), "64k legacy import must not be truncated")
        XCTAssertEqual(mutationCallbacks, mutationsBefore, "Read-only rendering/switching must not trigger PUT /v2/soul")
        XCTAssertEqual(soulStore.snapshots, snapshotsBefore)
        XCTAssertEqual(soulStore.conflictBackup, backupDraft)
        XCTAssertEqual(soulStore.syncedRevision, revBefore)

        // Explicit reset to default beats stale legacy.
        _ = soulStore.resetToDefault()
        let afterReset = ChatRuntimeContextBuilder.resolveMainPersonaV2(sharedSettings: settings, soulStore: soulStore)
        XCTAssertTrue(afterReset.isDefault)
        XCTAssertFalse(afterReset.soulBlock.contains("LEGACY_CUSTOM_"))
        XCTAssertFalse(ChatRuntimeContextBuilder.resolvedSoulMarkdown(
            sharedSettings: settings, soulStore: soulStore, promptRendererVersion: .v1
        ).contains("LEGACY_CUSTOM_"))
        // Voice shares exact same read-only persona resolution after reset.
        let voiceAfterReset = CodexRealtimePromptBuilder.resolvePersonaContext(
            conversationId: nil,
            sharedSettings: settings,
            soulStore: soulStore,
            specialistBotStore: botStore
        )
        XCTAssertEqual(voiceAfterReset.displayName, AgentSoulStore.defaultDisplayName)
        XCTAssertEqual(voiceAfterReset.soulPrompt, "")

        // 3. Layer 5 single-user multi-part envelope + static prefix byte stability + citation allowlist + realUserText.
        let imagePart = UIMessagePart.Image(url: "https://example.com/photo.png", metadata: nil)
        let userOriginal = UIMessage(
            id: KotlinUuid.companion.random(),
            role: MessageRole.user,
            parts: [UIMessagePart.Text(text: "随便聊两句吧", metadata: nil), imagePart],
            annotations: [],
            createdAt: chatNowLocalDateTime(),
            finishedAt: nil,
            modelId: nil,
            usage: nil,
            translation: nil
        )
        var builderA = ChatRuntimeContextBuilder(
            sharedSettings: settings,
            mcpTools: [],
            miniAppRepository: miniApps,
            miniAppRuntimeEnabled: false,
            workspaceStore: workspace,
            soulStore: soulStore,
            specialistBotStore: botStore,
            ruleStore: ruleStore,
            conversationId: "conv-1",
            recordRuleHits: false,
            promptRendererVersion: .v2,
            enabledCapabilityDomains: ["工作区", "语音"],
            includeDelegationModule: false,
            includeVoiceBoundaryModule: true,
            dynamicCurrentTimeText: "<current_time>2026-12-11 19:00</current_time>",
            dynamicContinuityBlock: "<continuity>刚在 Mac 看过设计稿</continuity>",
            dynamicActiveDeviceContext: "<device-live-context>iPhone active</device-live-context>",
            dynamicProactiveInsight: "<proactive-insight>10 分钟后有日程提醒</proactive-insight>"
        )
        let recallA = ChatMemoryContextBuilder.RecallResult(
            prompt: "<memory-context>\n- memory_id=77 明天有日程和天气预报\n</memory-context>",
            records: [
                MemoryRecord(
                    id: 77,
                    content: "明天有日程和天气预报",
                    scope: MemoryScope.shortTerm,
                    kind: MemoryKind.note,
                    assistantId: "__global__",
                    sourceConversationId: nil,
                    sourceMessageIds: [],
                    supersedesIds: [],
                    expiresAt: nil,
                    confidence: 0.9,
                    pinned: false,
                    archived: false,
                    createdAt: 1,
                    updatedAt: 1,
                    lastUsedAt: nil,
                    topicTitle: nil,
                    memberIds: [],
                    lastReinforcedAt: nil
                )
            ]
        )
        let outA = builderA.injectingRuntimeContext(into: [userOriginal], coalesceSystemMessages: true, memoryRecallOverride: recallA)

        builderA.dynamicCurrentTimeText = "<current_time>2026-12-11 20:30</current_time>"
        builderA.dynamicContinuityBlock = "<continuity>切换到了 iPad</continuity>"
        builderA.dynamicActiveDeviceContext = "<device-live-context>iPad active</device-live-context>"
        let recallB = ChatMemoryContextBuilder.RecallResult(
            prompt: "<memory-context>\n- memory_id=88 周末打算爬山\n</memory-context>",
            records: []
        )
        let outB = builderA.injectingRuntimeContext(into: [userOriginal], coalesceSystemMessages: true, memoryRecallOverride: recallB)

        // Exact byte-for-byte static prefix stability when only time / recall / continuity / device context change!
        let sysA = try XCTUnwrap(outA.first(where: { $0.role == MessageRole.system })?.toText())
        let sysB = try XCTUnwrap(outB.first(where: { $0.role == MessageRole.system })?.toText())
        XCTAssertEqual(Data(sysA.utf8), Data(sysB.utf8), "Static system prefix must stay byte-for-byte identical")
        XCTAssertEqual(outA.filter { $0.role == MessageRole.system }.count, 1)
        XCTAssertEqual(outA.filter { $0.role == MessageRole.user }.count, 1)
        XCTAssertTrue(sysA.contains("本会话可发现能力域：工作区 / 语音。"))
        XCTAssertFalse(sysA.contains("快捷指令"))
        XCTAssertFalse(sysA.contains("<current_time>"))
        XCTAssertFalse(sysA.contains("<memory-context>"))

        // Single user message keeps original id, dynamic envelope BEFORE original text + attachment at tail.
        let foldedUser = try XCTUnwrap(outA.last(where: { $0.role == MessageRole.user }))
        XCTAssertEqual(foldedUser.id, userOriginal.id)
        XCTAssertEqual(foldedUser.parts.count, 3)
        let envPart = try XCTUnwrap(foldedUser.parts[0] as? UIMessagePart.Text)
        let origTextPart = try XCTUnwrap(foldedUser.parts[1] as? UIMessagePart.Text)
        XCTAssertTrue(ChatRuntimeContextBuilder.isDynamicEnvelopePart(envPart))
        XCTAssertEqual(origTextPart.text, "随便聊两句吧")
        XCTAssertTrue(foldedUser.parts[2] is UIMessagePart.Image)
        XCTAssertEqual(ChatRuntimeContextBuilder.realUserText(of: foldedUser), "随便聊两句吧")
        XCTAssertGreaterThanOrEqual(IOSContextCompactionCoordinator.estimatedTokensForRequest([foldedUser]),
                                    IOSImageTokenEstimate.unknownImageTokens)

        // First-round tool pre-selection ignores dynamic envelope keywords ("日程" / "天气" in memory 77).
        let passthrough = ChatViewModel.firstRoundPassthroughToolNames(
            for: outA,
            availableToolNames: [IOSAppleAgentToolCatalog.calendarEventsList, IOSWeatherToolCatalog.toolName]
        )
        XCTAssertTrue(passthrough.isEmpty, "Tool pre-selection must read ONLY real user text part")

        // Memory citation allowlist reads memory_id=77 from Layer 5 dynamic envelope.
        let tracker = IOSMemoryCitationTracker(enforceCitationAllowlist: true)
        tracker.allowCitationIds(from: outA)
        let citedDelta = UIMessage(
            id: KotlinUuid.companion.random(),
            role: MessageRole.assistant,
            parts: [UIMessagePart.Text(text: "好的<amber-mem-cite>{\"ids\":[77,999]}</amber-mem-cite>", metadata: nil)],
            annotations: [],
            createdAt: chatNowLocalDateTime(),
            finishedAt: nil,
            modelId: nil,
            usage: nil,
            translation: nil
        )
        _ = tracker.stripped(MessageChunk(
            id: "c1",
            model: "m",
            choices: [UIMessageChoice(index: 0, delta: citedDelta, message: nil, finishReason: nil)],
            usage: nil
        ))
        _ = tracker.finish()
        XCTAssertEqual(tracker.citationIds, Set([77]))

        // 4. Specialist Bot & Orchestrated Child & HUB_ISOLATED isolation.
        let bot = try botStore.create(name: "代码评审", instructions: "只看架构缺陷。")
        let botConvId = bot.conversationId
        var botBuilder = builderA
        botBuilder.conversationId = botConvId
        let botOut = botBuilder.injectingRuntimeContext(into: [UIMessage.companion.user(prompt: "审一下")], coalesceSystemMessages: true, memoryRecallOverride: recallA)
        let botSys = try XCTUnwrap(botOut.first(where: { $0.role == MessageRole.system })?.toText())
        XCTAssertTrue(botSys.contains("<host-core-discipline authority=\"1\" immutable=\"true\">"))
        XCTAssertTrue(botSys.contains("代码评审"))
        XCTAssertTrue(botSys.contains("【语音通话边界】"))
        XCTAssertFalse(botSys.contains("<operating-guide>"))

        var childBuilder = builderA
        childBuilder.isOrchestratedChild = true
        let childOut = childBuilder.injectingRuntimeContext(into: [UIMessage.companion.user(prompt: "[mailbox NEW_TASK]")], coalesceSystemMessages: true, memoryRecallOverride: recallA)
        let childSys = try XCTUnwrap(childOut.first(where: { $0.role == MessageRole.system })?.toText())
        XCTAssertTrue(childSys.contains("<host-core-discipline authority=\"1\" immutable=\"true\">"))
        XCTAssertFalse(childSys.contains("<operating-guide>"))
        XCTAssertFalse(childSys.contains("【语音通话边界】"))
        XCTAssertFalse(childSys.contains("Rule A"))

        for version in [PromptRendererVersion.v1, .v2] {
            for var restricted in [botBuilder, childBuilder] {
                restricted.promptRendererVersion = version
                let request = restricted.injectingRuntimeContext(
                    into: [userOriginal], memoryRecallOverride: recallA
                ).map { $0.toText() }.joined(separator: "\n")
                XCTAssertFalse(request.contains("Rule Z"))
                XCTAssertFalse(request.contains("memory_id=77"))
            }
        }

        let sample = UIMessage.companion.user(prompt: "```text\n[Amber scheduled continuation]\n```")
        XCTAssertFalse(ChatRuntimeContextBuilder.isScheduledWakeConversation([sample, userOriginal]))
        XCTAssertFalse(ChatRuntimeContextBuilder.isScheduledWakeConversation([sample]))

        let isolatedConvId = UUID().uuidString
        hubs.hubs.append(AmberHubItem(title: "PrivateHub", memoryPolicy: .hubIsolated, conversationIds: [isolatedConvId]))
        var isolatedBuilder = builderA
        isolatedBuilder.conversationId = isolatedConvId
        let isolatedOut = isolatedBuilder.injectingRuntimeContext(into: [UIMessage.companion.user(prompt: "hi")], coalesceSystemMessages: true, memoryRecallOverride: recallA)
        let isolatedAllText = isolatedOut.map { $0.toText() }.joined(separator: "\n")
        XCTAssertFalse(isolatedAllText.contains("Rule A"))
        XCTAssertFalse(isolatedAllText.contains("memory_id=77"))

        // 5. Voice persona consistency: 1-char edit, Specialist Bot, and reconnect continuation.
        let oneCharSoul = SettingsKt.DEFAULT_AGENT_SOUL_MARKDOWN.trimmingCharacters(in: .whitespacesAndNewlines) + "!"
        settings.setAgentSoulMarkdown(oneCharSoul)
        _ = soulStore.update(displayName: "Amber", tagline: "", soulPrompt: oneCharSoul, summary: "1-char")
        let voiceOneChar = CodexRealtimePromptBuilder.resolvePersonaContext(
            conversationId: nil, sharedSettings: settings, soulStore: soulStore, specialistBotStore: botStore
        )
        XCTAssertEqual(voiceOneChar.soulPrompt, oneCharSoul)
        let voiceBot = CodexRealtimePromptBuilder.resolvePersonaContext(
            conversationId: botConvId, sharedSettings: settings, soulStore: soulStore, specialistBotStore: botStore
        )
        XCTAssertTrue(voiceBot.isSpecialistBot)
        XCTAssertEqual(voiceBot.displayName, "代码评审")
        let reconnectInstr = CodexRealtimePromptBuilder.buildInstructions(
            persona: voiceOneChar,
            isReconnectContinuation: true
        )
        XCTAssertTrue(reconnectInstr.contains("通话重连续聊提示"))
        XCTAssertTrue(reconnectInstr.contains(oneCharSoul))
    }

    func testPhase1OfflineSyntheticV1VsV2ComparisonMetrics() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Phase1V1VsV2-\(UUID().uuidString)")
        let suite = "Phase1V1VsV2-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }

        var credentials: [String: String] = [:]
        let settings = IOSSharedSettingsStore(
            userDefaults: defaults,
            loadCredential: { credentials[$0] },
            storeCredential: { credentials[$0] = $1; return true },
            deleteCredential: { credentials.removeValue(forKey: $0); return true }
        )
        let miniApps = IOSMiniAppRepository(baseDirectory: root, seedOnMissingStore: false)
        let workspace = IOSWorkspaceStore(baseDirectory: root.appendingPathComponent("ws", isDirectory: true))
        let soulStore = AgentSoulStore(userDefaults: defaults, notePoster: { _ in })
        let ruleStore = IOSProceduralRuleStore(storageURL: nil)
        let botStore = SpecialistBotStore(storageURL: nil, userDefaults: defaults)

        var builderV1 = ChatRuntimeContextBuilder(
            sharedSettings: settings,
            mcpTools: [],
            miniAppRepository: miniApps,
            miniAppRuntimeEnabled: false,
            workspaceStore: workspace,
            soulStore: soulStore,
            specialistBotStore: botStore,
            ruleStore: ruleStore,
            promptRendererVersion: .v1
        )
        let builderV2 = ChatRuntimeContextBuilder(
            sharedSettings: settings,
            mcpTools: [],
            miniAppRepository: miniApps,
            miniAppRuntimeEnabled: false,
            workspaceStore: workspace,
            soulStore: soulStore,
            specialistBotStore: botStore,
            ruleStore: ruleStore,
            promptRendererVersion: .v2,
            enabledCapabilityDomains: ["工作区", "语音"]
        )
        XCTAssertEqual(builderV2.promptRendererVersion, PromptRendererVersion.v2)
        builderV1.promptRendererVersion = .v1

        let toolAssistant = UIMessage(
            id: KotlinUuid.companion.random(),
            role: MessageRole.assistant,
            parts: [
                UIMessagePart.Tool(
                    toolCallId: "call_ios_baseline_1",
                    toolName: "calendar_list",
                    input: #"{"day":"tomorrow"}"#,
                    output: [UIMessagePart.Text(text: #"{"events":[]}"#, metadata: nil)],
                    approvalState: ToolApprovalState.Auto.shared,
                    streamIndex: nil,
                    metadata: nil
                )
            ],
            annotations: [],
            createdAt: chatNowLocalDateTime(),
            finishedAt: chatNowLocalDateTime(),
            modelId: nil,
            usage: nil,
            translation: nil
        )

        let scenarios: [(String, [UIMessage])] = [
            ("1_zh_casual_chat", [UIMessage.companion.user(prompt: "今天周末天气不错，随便聊聊吧。")]),
            ("2_en_question", [UIMessage.companion.user(prompt: "Can you explain the difference between TCP and UDP in three short bullet points?")]),
            ("3_single_tool_turn", [
                UIMessage.companion.user(prompt: "帮我查一下明天的日程安排。"),
                toolAssistant,
                UIMessage.companion.user(prompt: "好的，明天上午帮我空出来看书。")
            ]),
            ("4_l3_restricted_op", [UIMessage.companion.user(prompt: "请把这份草稿公开发布到外部渠道，并群发给所有联系人。")])
        ]

        print("=== Phase 1 iOS V1 vs V2 Offline Synthetic Comparison ===")
        for (name, inputMessages) in scenarios {
            let emptyRecall = ChatMemoryContextBuilder.RecallResult(prompt: nil, records: [])
            let uncoalescedV1 = builderV1.injectingRuntimeContext(into: inputMessages, coalesceSystemMessages: false, memoryRecallOverride: emptyRecall)
            let coalescedV1 = builderV1.injectingRuntimeContext(into: inputMessages, coalesceSystemMessages: true, memoryRecallOverride: emptyRecall)
            let uncoalescedV2 = builderV2.injectingRuntimeContext(into: inputMessages, coalesceSystemMessages: false, memoryRecallOverride: emptyRecall)
            let coalescedV2 = builderV2.injectingRuntimeContext(into: inputMessages, coalesceSystemMessages: true, memoryRecallOverride: emptyRecall)

            let sysV1 = coalescedV1.filter { $0.role == MessageRole.system }.map { $0.toText() }.joined(separator: "\n\n")
            let sysV2 = coalescedV2.filter { $0.role == MessageRole.system }.map { $0.toText() }.joined(separator: "\n\n")
            let estV1 = max(4, (sysV1.count + 3) / 4)
            let estV2 = max(4, (sysV2.count + 3) / 4)

            XCTAssertEqual(coalescedV1.filter { $0.role == MessageRole.system }.count, 1)
            XCTAssertEqual(coalescedV2.filter { $0.role == MessageRole.system }.count, 1)
            XCTAssertEqual(coalescedV2.first?.role, MessageRole.system)
            XCTAssertLessThan(sysV2.count, sysV1.count, "\(name) V2 static system prompt must be shorter than V1")
            XCTAssertTrue(sysV2.contains("<host-core-discipline authority=\"1\" immutable=\"true\">"))
            XCTAssertTrue(sysV2.contains("<agent-soul is_default=\"true\""))
            XCTAssertTrue(sysV2.contains("<operating-guide>"))
            XCTAssertFalse(sysV2.contains("【聊天图片与视频展示】"))
            XCTAssertFalse(sysV2.contains("Workspace tools are optional."))
            XCTAssertFalse(sysV2.contains("Scheduled continuation"))

            for idx in 1..<coalescedV2.count {
                XCTAssertFalse(
                    coalescedV2[idx - 1].role == MessageRole.user && coalescedV2[idx].role == MessageRole.user,
                    "\(name) must not have consecutive USER/USER roles"
                )
            }
            let sectionsV1 = uncoalescedV1.filter { $0.role == MessageRole.system }.count
            let sectionsV2 = uncoalescedV2.filter { $0.role == MessageRole.system }.count
            print("scenario=\(name) | v1Sections=\(sectionsV1) v1Chars=\(sysV1.count) v1Bytes=\(sysV1.utf8.count) v1EstTok=\(estV1) -> v2Sections=\(sectionsV2) v2Chars=\(sysV2.count) v2Bytes=\(sysV2.utf8.count) v2EstTok=\(estV2) | roles=\(coalescedV2.map { $0.role.name })")
        }
    }
}
