import XCTest
@preconcurrency import Shared
@testable import iosApp

@MainActor
final class IOSEditableToolTests: XCTestCase {
    private func runtime(wake: IOSWakeScheduler? = nil, root: URL? = nil, failKeychain: Bool = false, phoneDefaults: UserDefaults? = nil) throws -> ChatToolRuntime {
        let defaults = try XCTUnwrap(phoneDefaults ?? UserDefaults(suiteName: "editable.\(UUID())"))
        var secrets: [String:String] = [:]
        let store = IOSMcpConfigStore(userDefaults: defaults, loadCredential: { secrets[$0] },
            storeCredential: { secrets[$0] = $1; return true }, deleteCredential: { secrets[$0] = nil; return true })
        let shared = IOSSharedSettingsStore(userDefaults: defaults, loadCredential: { secrets[$0] },
            storeCredential: { if failKeychain { return false }; secrets[$0] = $1; return true },
            deleteCredential: { if failKeychain { return false }; secrets[$0] = nil; return true })
        let manager = IOSMcpManager(serverProvider: { store.servers },
            discoveredToolSink: { store.mergeDiscoveredTools(named: $0, tools: $1) },
            clientFactory: { _ in EditableClient() })
        return ChatToolRuntime(settingsStore: SettingsStore(userDefaults: defaults), sharedSettings: shared,
            localToolExecutor: nil, searchTransport: IOSURLSessionSearchHTTPTransport(),
            mcpManager: manager, mcpConfigStore: store, recipeStoreBaseDirectory: root, wakeScheduler: wake,
            phoneControl: phoneDefaults.map {
                IOSPhoneControlController(defaults: $0, credentials: MemoryPairingStore(data: nil), localTunnel: PhoneControlTunnelStub())
            })
    }

    private func pending(_ name: String, _ args: [String:Any], managed: Bool = true,
                         daily: Bool = true, conversationId: KotlinUuid? = nil) -> ChatPendingToolApproval {
        let call = UIMessagePart.Tool(toolCallId: UUID().uuidString, toolName: name, input: IOSWorkspaceStore.json(args),
            output: [], approvalState: ToolApprovalState.Auto.shared, streamIndex: nil, metadata: nil)
        return ChatPendingToolApproval(toolCall: call, providerSetting: IOSChatForegroundFixtures.makeProviderSetting(),
            params: IOSChatForegroundFixtures.makeParams(toolNames: [name]), runId: "r", startedAt: 1, inputDigest: "",
            conversationId: conversationId, baseMessages: [IOSChatForegroundFixtures.assistantMessage(parts: [call])],
            executionPolicy: IOSExecutionPolicySnapshot(capabilityPolicies: [:], globalAutoApproveEnabled: daily,
                highRiskAutoApproveEnabled: managed, execJavaScriptEnabled: false, webSearchEnabled: true))
    }

    private func execute(_ runtime: ChatToolRuntime, _ request: ChatPendingToolApproval) async -> ChatToolRuntimeResult {
        await runtime.execute(.init(kind: .advanced, toolCall: request.toolCall), context: request)
    }

    func testCustomResidentBudgetTrimsOnlyOuterWhitespace() {
        XCTAssertEqual(ResidentMemoryBudget.parseCustom(" \n8000 \t"), 8000)
        XCTAssertNil(ResidentMemoryBudget.parseCustom("8 000"))
        XCTAssertNil(ResidentMemoryBudget.parseCustom(" 12001 "))
    }

    func testApprovalRechecksResidentBudgetLock() async throws {
        let suite = "budget.approval.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let rt = try runtime(phoneDefaults: defaults)
        let request = pending("app_config", ["domain": "memory", "action": "set", "values": ["residentBudget": 8000]],
                              managed: false, daily: false)
        guard case .waitingForApproval(.mcp) = await execute(rt, request) else { return XCTFail("未进入审批") }
        rt.sharedSettings.residentBudget.locked = true
        let messages = await rt.finishMcpApproval(pending: request, allow: true)
        let tool = try XCTUnwrap(messages.flatMap { $0.getTools() }.first { $0.toolCallId == request.toolCall.toolCallId })
        let output = try XCTUnwrap(tool.output.first as? UIMessagePart.Text)
        XCTAssertEqual(ChatToolCallParsing.jsonObject(output.text)?["status"] as? String, "locked")
        XCTAssertEqual(rt.sharedSettings.residentBudget.value, 4000)
    }

    private func withBudgetFixture(core: Int = 0, topics: Int = 0, facts: [MemoryRecord] = [],
                                   maxItems: Int = 24,
                                   test: (ChatRuntimeContextBuilder, IOSMemoryPersistence) async throws -> Void) async throws {
        let suite = "budget.fixture.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let original = IosMemoryFactory.shared.snapshotRecords()
        defer {
            IosMemoryFactory.shared.replaceAll(records: original)
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let rt = try runtime(root: root, phoneDefaults: defaults)
        rt.sharedSettings.setMemoryRuntimeEnabled(core: true, shortTerm: true, longTerm: true)
        let args: [String: Any] = ["domain": "memory", "values": ["maxItems": maxItems]]
        let result = try await rt.appConfig("set", args, pending("app_config", args), gateway: MacGatewayStore(defaults: defaults))
        XCTAssertEqual(result["ok"] as? Bool, true)
        let store = IOSMemoryPersistence(fileURL: root.appendingPathComponent("memories.json"))
        store.load()
        let prior = IosMemoryFactory.shared.snapshotRecords()
        var records = facts
        for index in 0..<(core + topics) {
            let isTopic = index >= core
            records.append(MemoryRecord(id: Int32(index + 1), content: "常驻样本第\(index + 1)条", scope: .core,
                kind: isTopic ? .topic : .user, assistantId: "__global__", sourceConversationId: nil, sourceMessageIds: [],
                supersedesIds: [], expiresAt: nil, confidence: 1, pinned: index == 0 && !isTopic, archived: false,
                createdAt: 1, updatedAt: 2, lastUsedAt: nil, topicTitle: isTopic ? "归档导航使用说明第\(index)章" : nil,
                memberIds: [], lastReinforcedAt: nil))
        }
        IosMemoryFactory.shared.replaceAll(records: records)
        XCTAssertTrue(store.persist(previousRecords: prior))
        let builder = ChatRuntimeContextBuilder(sharedSettings: rt.sharedSettings, mcpTools: [],
            miniAppRepository: IOSMiniAppRepository(baseDirectory: root), miniAppRuntimeEnabled: false,
            memoryStore: store, promptRendererVersion: .v2)
        try await test(builder, store)
    }

    func testResidentUsageWithoutUserOmitsNavigation() async throws {
        try await withBudgetFixture(core: 1, topics: 120) { builder, store in
            let messages = builder.injectingRuntimeContext(into: [.companion.assistant(prompt: "工具已完成")])
            let core = try XCTUnwrap(builder.staticCoreMemoryResult().prompt)
            XCTAssertTrue(messages.contains { $0.toText().contains(core) })
            XCTAssertFalse(messages.contains { $0.toText().contains("<memory-wiki-index>") })
            XCTAssertEqual(store.health.latestPrompt?.residentChars, core.count)
            XCTAssertEqual(store.health.latestPrompt?.residentTruncated, false)
        }
    }

    func testResidentUsageWaitsForFinalUploadAndFollowsCarrier() async throws {
        try await withBudgetFixture(core: 1, topics: 120) { builder, store in
            let harness = IOSChatForegroundHarness(toolNames: [])
            let core = try XCTUnwrap(builder.staticCoreMemoryResult().prompt)
            let messages = [UIMessage.companion.user(prompt: "检查"), UIMessage.companion.assistant(prompt: "完成")]
            var passes = 0
            harness.bindings.messagesByInjectingRuntimeContextForRun = { input, _, override, _ in
                passes += 1
                return builder.injectingRuntimeContext(into: input, coalesceSystemMessages: false, memoryRecallOverride: override)
            }
            harness.bindings.prepareImageAttachments = { input, _, _, _ in
                XCTAssertNil(store.health.latestPrompt, "首遍估算不能写入体检")
                XCTAssertTrue(input.contains { $0.toText().contains("<memory-wiki-index>") })
                // Attachment expansion after the first estimate forces the real final fitter to drop this user.
                var expanded = input
                let i = try XCTUnwrap(expanded.lastIndex { $0.role == .user })
                let user = expanded[i]
                expanded[i] = user.doCopy(id: user.id, role: user.role,
                    parts: user.parts + [UIMessagePart.Text(text: String(repeating: "x", count: 900_000), metadata: nil)],
                    annotations: user.annotations, createdAt: user.createdAt, finishedAt: user.finishedAt,
                    modelId: user.modelId, usage: user.usage, translation: user.translation)
                return expanded
            }
            let prep = ChatRunUploadPreparation(runId: "budget-fit", conversationId: nil,
                settings: builder.sharedSettings.snapshot, toolExposureBridge: harness.toolExposureBridge,
                mcpEnabled: { false }, bindings: harness.bindings, isCurrentRun: { true }, onPreparedUpload: { _, _, _ in })
            let result = try await prep.prepareUploadMessages(messages, provider: harness.providerSetting, params: harness.params)
            XCTAssertEqual(passes, 1)
            XCTAssertFalse(result.contains { $0.id == messages[0].id })
            XCTAssertTrue(result.contains { $0.toText().contains(core) })
            XCTAssertEqual(store.health.latestPrompt?.residentChars, core.count)
            XCTAssertEqual(store.health.latestPrompt?.totalMemoryPromptChars, core.count)
            XCTAssertEqual(store.health.latestPrompt?.residentTruncated, false)
        }
    }

    func testResidentJevDedupRetainsOnlyUncoveredOmissions() async throws {
        try await withBudgetFixture(core: 13, maxItems: 1) { builder, store in
            let user = UIMessage.companion.user(prompt: "检查")
            let first = builder.memoryRecallResult(for: [user])
            XCTAssertEqual(first.ids, [1])
            let partial = builder.injectingRuntimeContext(into: [user], memoryRecallOverride: first)
            XCTAssertTrue(partial.last?.toText().contains("常驻样本第1条") == true)
            XCTAssertFalse(partial.contains { $0.toText().contains("常驻样本第13条") })
            XCTAssertEqual(store.health.latestPrompt?.residentTruncated, true)
            let covered = ChatMemoryContextBuilder.contextPromptResult(
                records: store.records.filter { [1, 13].contains($0.id) }, runtime: nil)
            XCTAssertEqual(Set(covered.ids), [1, 13])
            _ = builder.injectingRuntimeContext(into: [user], memoryRecallOverride: covered)
            XCTAssertEqual(store.health.latestPrompt?.residentTruncated, false)
        }
    }

    private func saveBudgetExperience(_ store: IOSMemoryPersistence) throws {
        let source = IOSAgentTaskEvidence(sourceMessageId: "u", completionMessageId: "a", task: "检查 alpha 主机",
            toolCallId: "ssh1", toolName: "terminal_execute", observation: "alpha 主机需要指定端口 2222 才能连接。")
        let candidate = IOSAgentExperienceCandidate(content: source.observation, toolCallId: source.toolCallId,
            quote: source.observation, context: "alpha", expiresInDays: 1)
        try store.experiences.save([candidate], evidence: [source], conversationId: "c",
                                   now: Int64(Date().timeIntervalSince1970 * 1000))
    }

    func testResidentCoreDoesNotConsumeExperienceSlots() async throws {
        try await withBudgetFixture(core: 12, maxItems: 12) { builder, store in
            try saveBudgetExperience(store)
            XCTAssertEqual(builder.staticCoreMemoryResult().ids.count, 12)
            let messages = builder.injectingRuntimeContext(into: [.companion.user(prompt: "检查 alpha 主机")])
            XCTAssertTrue(messages.last?.toText().contains("alpha 主机需要指定端口 2222") == true)
        }
    }

    func testResident8000PreservesFactsProfileAndExperience() async throws {
        func fact(_ id: Int32, _ text: String, _ kind: MemoryKind) -> MemoryRecord {
            MemoryRecord(id: id, content: text, scope: .longTerm, kind: kind, assistantId: "__long_term__",
                sourceConversationId: nil, sourceMessageIds: [], supersedesIds: [], expiresAt: nil,
                confidence: 1, pinned: false, archived: false, createdAt: 1, updatedAt: 2, lastUsedAt: nil,
                topicTitle: nil, memberIds: [], lastReinforcedAt: nil)
        }
        let facts = [fact(201, "偏好中文", .user), fact(202, "alpha 项目清单", .project)]
        try await withBudgetFixture(core: 1, topics: 130, facts: facts) { builder, store in
            XCTAssertTrue(store.saveProfile(IOSMemoryProfile(items: [.init(text: "偏好使用中文回答", memoryIds: [201])],
                sourceVersions: ["201": 2], generatedAt: 3)))
            try saveBudgetExperience(store)
            @MainActor func assemble(_ budget: Int) throws -> String {
                builder.sharedSettings.residentBudget.set(budget)
                let messages = builder.injectingRuntimeContext(into: [.companion.user(prompt: "检查 alpha 主机")])
                let text = try XCTUnwrap(messages.last?.toText())
                let start = try XCTUnwrap(text.range(of: "<memory-wiki-index>"))
                let end = try XCTUnwrap(text.range(of: "</memory-wiki-index>"))
                let actual = text[start.lowerBound..<end.upperBound].count + (try XCTUnwrap(builder.staticCoreMemoryResult().prompt)).count
                XCTAssertEqual(store.health.latestPrompt?.residentChars, actual)
                XCTAssertLessThanOrEqual(actual, budget)
                if budget == 8000 { XCTAssertGreaterThan(actual, 4000) }
                let dynamic = String(text[end.upperBound...])
                for expected in ["<memory-context>", "alpha 项目清单", "<user-profile>", "偏好使用中文回答",
                                 "<task-experiences>", "alpha 主机需要指定端口 2222"] {
                    XCTAssertTrue(dynamic.contains(expected), expected)
                }
                return dynamic
            }
            let standard = try assemble(4000)
            XCTAssertEqual(try assemble(8000), standard)
        }
    }

    func testResidentBudgetToolAndPrompt() async throws {
        let suite = "budget.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let original = IosMemoryFactory.shared.snapshotRecords()
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
            IosMemoryFactory.shared.replaceAll(records: original)
        }
        let rt = try runtime(root: root, phoneDefaults: defaults)
        let settings = rt.sharedSettings
        XCTAssertTrue(settings.restoreSnapshot(IosSettingsMutations.shared.setMemoryRuntimeEnabled(
            settings: settings.snapshot, enableCoreMemory: true, enableShortTermMemory: true, enableLongTermMemory: true
        )))
        let initial = IosSettingsJsonBridge.shared.encode(settings: settings.snapshot)
        typealias Fields = [String: Any]
        func call(_ patch: Fields? = nil) async throws -> Fields {
            var args: Fields = ["domain": "memory", "action": patch == nil ? "get" : "set"]
            args["values"] = patch
            let request = pending("app_config", args)
            let json = await rt.executeEditable(request, input: request.toolCall.input)
            return try XCTUnwrap(ChatToolCallParsing.jsonObject(json))
        }
        func read() async throws -> Fields {
            let response = try await call()
            return try XCTUnwrap(response["values"] as? Fields)
        }
        let metadata = try await read()
        XCTAssertEqual(metadata["residentBudgetDefault"] as? Int, 4000)
        XCTAssertEqual(metadata["residentBudget"] as? Int, 4000)
        XCTAssertEqual(metadata["residentBudgetPresets"] as? [Int], [2000, 4000, 8000])
        XCTAssertEqual(metadata["residentBudgetMin"] as? Int, 2000)
        XCTAssertEqual(metadata["residentBudgetMax"] as? Int, 12000)
        let oldUsage = #"{"residentChars":2212,"residentBudget":1000,"totalMemoryPromptChars":3500}"#
        try Data(oldUsage.utf8).write(to: root.appendingPathComponent("prompt-usage.json"))
        let store = IOSMemoryPersistence(fileURL: root.appendingPathComponent("memories.json"))
        store.load()
        func health() -> MemoryHealthCheckSnapshot {
            MemoryHealthCheckSnapshot(store.memoryHealthSnapshot(budget: settings.residentBudget.value))
        }
        XCTAssertEqual(health().maxPromptCharsBudget, 4000)
        XCTAssertEqual(health().residentInjectedChars, 2212)
        XCTAssertFalse(health().overBudget)
        XCTAssertNil(health().residentTruncated)
        store.health.recordPrompt(residentChars: 2212, totalChars: 3500, budget: 4000, truncated: false)
        let lowered = try await call(["residentBudget": 2000])
        XCTAssertEqual(lowered["ok"] as? Bool, true)
        let current = try await read()
        XCTAssertEqual(current["residentBudgetEffective"] as? Int, 2000)
        XCTAssertTrue(health().overBudget)
        XCTAssertEqual(health().residentTruncated, false)
        let prior = IosMemoryFactory.shared.snapshotRecords()
        let topics = (1...90).map { id in
            MemoryRecord(id: Int32(id), content: "隔离样本", scope: .core, kind: .topic,
                         assistantId: "__global__", sourceConversationId: nil, sourceMessageIds: [],
                         supersedesIds: [], expiresAt: nil, confidence: 1, pinned: false, archived: false,
                         createdAt: 1, updatedAt: 2, lastUsedAt: nil, topicTitle: "测试导航链接第\(id)节",
                         memberIds: [], lastReinforcedAt: nil)
        }
        IosMemoryFactory.shared.replaceAll(records: topics)
        XCTAssertTrue(store.persist(previousRecords: prior))
        var builder = ChatRuntimeContextBuilder(sharedSettings: settings, mcpTools: [],
            miniAppRepository: IOSMiniAppRepository(baseDirectory: root), miniAppRuntimeEnabled: false,
            memoryStore: store, promptRendererVersion: .v2)
        func assemble() throws -> Int {
            let text = builder.injectingRuntimeContext(into: [UIMessage.companion.user(prompt: "测试")])
                .map { $0.toText() }.joined()
            let start = try XCTUnwrap(text.range(of: "<memory-wiki-index>"))
            let end = try XCTUnwrap(text.range(of: "</memory-wiki-index>"))
            let count = text[start.lowerBound..<end.upperBound].count
            XCTAssertEqual(health().residentInjectedChars, count)
            XCTAssertEqual(store.health.latestPrompt?.residentBudget, settings.residentBudget.value)
            XCTAssertLessThanOrEqual(count, settings.residentBudget.value)
            return count
        }
        let small = try assemble()
        XCTAssertTrue(health().residentTruncated == true)
        XCTAssertFalse(health().overBudget)
        let reset = try await call(["residentBudget": "default"])
        XCTAssertEqual(reset["ok"] as? Bool, true)
        XCTAssertEqual(health().maxPromptCharsBudget, 4000)
        XCTAssertGreaterThan(try assemble(), small)
        builder.promptRendererVersion = .v1
        XCTAssertGreaterThan(try assemble(), small)
        let custom = pending("app_config", ["domain":"memory", "action":"set", "values":["residentBudget":5243]])
        guard case .completed = await execute(rt, custom) else { return XCTFail("Unexpected approval") }
        let reread = try await read()
        XCTAssertEqual(reread["residentBudget"] as? Int, 5243)
        for invalid in [true, 1999, 12001, 4000.5] as [Any] {
            let rejected = try await call(["residentBudget": invalid])
            XCTAssertEqual(rejected["ok"] as? Bool, false)
        }
        settings.residentBudget.locked = true
        for patch: Fields in [["residentBudget": 8000, "core": false], ["residentBudget":"default"]] {
            let denied = try await call(patch)
            XCTAssertEqual(denied["status"] as? String, "locked")
            XCTAssertEqual(settings.residentBudget.value, 5243)
        }
        let reopened = try runtime(root: root, phoneDefaults: defaults).sharedSettings.residentBudget
        XCTAssertTrue(reopened.locked)
        XCTAssertEqual(reopened.value, 5243)
        XCTAssertEqual(IosSettingsJsonBridge.shared.encode(settings: settings.snapshot), initial)
    }

    func testRedactedBatchTailSurvivesApproval() async throws {
        let rt = try runtime()
        let config = pending("app_config", ["action":"set","domain":"settings","values":["fontScale":1.2]], managed:false)
        let mcp = pending("mcp_manage", ["action":"add","name":"new","url":"https://new.example","headers":["Authorization":"fixture"]])
        let calls = [config.toolCall, mcp.toolCall]
        let held = rt.dynamicToolLifecycle.sshArguments
        held.stageBatch(runId: "r", inputs: calls.map { ($0.toolCallId, $0.input) })
        let sanitized = IOSSecretArgumentRedaction.redactingSecrets(in: IOSChatForegroundFixtures.assistantMessage(parts: calls))
        for (index, original) in [config, mcp].enumerated() {
            let call = try XCTUnwrap(sanitized.parts[index] as? UIMessagePart.Tool)
            XCTAssertTrue(IOSSecretArgumentRedaction.containsRedactedSecretArgument(call.input))
            let restored = ChatPendingToolApproval(toolCall: call, providerSetting: original.providerSetting, params: original.params,
                runId: "r", startedAt: 1, inputDigest: "", conversationId: nil, baseMessages: [sanitized],
                executionPolicy: original.executionPolicy)
            let outcome = await execute(rt, restored)
            if index == 0 {
                guard case .waitingForApproval = outcome else { return XCTFail("Expected settings card") }
                _ = await rt.finishMcpApproval(pending: restored, allow: true)
            } else {
                guard case .waitingForApproval = outcome else { return XCTFail("Expected credential card") }
                _ = await rt.finishMcpApproval(pending: restored, allow: true)
            }
        }
        XCTAssertEqual(rt.sharedSettings.defaults.double(forKey: IOSDisplayPreferenceKeys.fontScale), 1.2)
        XCTAssertEqual(rt.mcpConfigStore.servers.first?.headers["Authorization"], "fixture")
        XCTAssertEqual(held.count, 0)
    }

    func testScheduleStyleOnlyKeepsExistingReminderAndReturnsLayoutByID() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let scheduler = IOSWakeScheduler(store: IOSWakeTaskStore(fileURL: file))
        let runtime = try runtime(wake: scheduler)
        let source = pending("data_manage", [:])
        let conversation = KotlinUuid.companion.random()
        let request = ChatPendingToolApproval(toolCall: source.toolCall, providerSetting: source.providerSetting,
            params: source.params, runId: "r", startedAt: 1, inputDigest: "", conversationId: conversation,
            baseMessages: [IOSChatForegroundFixtures.userMessage("提醒我")])
        let plan = try scheduler.store.schedule(conversationID: conversation.toHexDashString(), sourceRunID: "src",
            origin: .init(userMessageID: "u", userText: "提醒我"), title: "提醒", prompt: "提醒我",
            fireAt: Date().addingTimeInterval(3600), event: nil, requiresForeground: false, requestID: "req")
        try scheduler.store.markReminderRequested(id: plan.id)
        let reminder = scheduler.store.task(id: plan.id)?.reminderRequestedAt
        XCTAssertNotNil(reminder)
        let template = ["nodes":[["type":"Text","id":"root","bind":"/data/body"]]]
        func invoke(_ action: String, _ values: [String:Any] = [:]) async -> [String:Any]? {
            let json = IOSWorkspaceStore.json(["domain":"schedule", "id":plan.id, "action":action, "values":values])
            let output = await runtime.executeEditable(request, input: json, confirmed: true)
            return ChatToolCallParsing.jsonObject(output)
        }
        let result = await invoke("update", ["ui_template":template])
        XCTAssertEqual(result?["ok"] as? Bool, true)
        XCTAssertNil(result?["previous_cloud_reminder"])
        XCTAssertEqual(scheduler.store.task(id: plan.id)?.fireAt, plan.fireAt)
        XCTAssertEqual(scheduler.store.task(id: plan.id)?.reminderRequestedAt, reminder)
        let detail = await invoke("get")
        XCTAssertNotNil((detail?["ui_template"] as? [String:Any])?["nodes"])
        XCTAssertEqual(detail?["ui_template_revision"] as? Int, 1)
        let malformed = await invoke("update", ["ui_template":template,"reset_ui_template":true])
        XCTAssertEqual(malformed?["ok"] as? Bool, false)
        let unknown = await invoke("update", ["typo":true])
        XCTAssertEqual(unknown?["ok"] as? Bool, false)
        XCTAssertEqual(scheduler.store.task(id: plan.id)?.uiTemplateRevision, 1)
    }

    func testScheduleApprovalInForegroundAndBackground() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let scheduler = IOSWakeScheduler(store: IOSWakeTaskStore(fileURL: file))
        let rt = try runtime(wake: scheduler)
        let owner = KotlinUuid.companion.random()
        let plan = try scheduler.store.schedule(conversationID: owner.toHexDashString(), sourceRunID: "src",
            origin: .init(userMessageID: "u", userText: "提醒我"), title: "提醒", prompt: "提醒我",
            fireAt: Date().addingTimeInterval(3600), event: nil, requiresForeground: false, requestID: "req")
        let template = ["nodes":[["type":"Text","id":"root","bind":"/data/body"]]]
        let args: [String:Any] = ["domain":"schedule", "id":plan.id, "action":"update", "values":["ui_template":template]]
        XCTAssertFalse(IOSEditableTool.requiresConfirmation("data_manage", args))
        let params = IOSChatForegroundFixtures.makeParams(toolNames: [], tools: IOSEditableTool.declarations)
        for (daily, managed) in [(false, false), (true, false), (true, true)] {
            let request = pending("data_manage", args, managed: managed, daily: daily, conversationId: owner)
            let outcome = await execute(rt, request)
            let executors = rt.backgroundToolExecutors(providerSetting: request.providerSetting, params: params,
                runId: "r", conversationId: owner, executionPolicy: request.executionPolicy)
            let executor = try XCTUnwrap(executors["data_manage"])
            if !daily {
                guard case .waitingForApproval(.mcp(let card)) = outcome else { return XCTFail("missing confirmation") }
                XCTAssertEqual(card.title, "确认数据操作")
                XCTAssertTrue(card.reason.contains("卡片样式"))
                _ = await rt.finishMcpApproval(pending: request, allow: false)
                guard case .denied = await BackgroundExecutor(base: executor).run(request.toolCall) else {
                    return XCTFail("cautious background write")
                }
                XCTAssertNil(scheduler.store.task(id: plan.id)?.uiTemplate)
                continue
            }
            guard case .completed = outcome else { return XCTFail("unexpected approval") }
            XCTAssertNotNil(scheduler.store.task(id: plan.id)?.uiTemplate)
            let reset = pending("data_manage", ["domain":"schedule", "id":plan.id, "action":"update",
                                                "values":["reset_ui_template":true]])
            guard case .filled(let text) = await BackgroundExecutor(base: executor).run(reset.toolCall) else {
                return XCTFail("background update denied")
            }
            XCTAssertEqual(ChatToolCallParsing.jsonObject(text)?["ok"] as? Bool, true)
            XCTAssertNil(scheduler.store.task(id: plan.id)?.uiTemplate)
        }
    }

    func testEditableApprovalPresentationAndDailyScope() {
        for (name, title) in [("data_manage","确认数据操作"), ("app_config","确认设置变更"),
                              ("mcp_manage","确认 MCP 配置"), ("composer_draft","确认发送草稿")] {
            let card = McpToolApprovalRequest(id: "1", serverName: "Amber", toolName: name, argumentsPreview: "", reason: "")
            XCTAssertEqual(card.title, title)
            XCTAssertNotEqual(card.systemImage, "point.3.connected.trianglepath.dotted")
            XCTAssertEqual(ChatToolApprovalPrompt.mcp(card).toolTitle, card.displayToolName)
        }
        for action in ["update", "enable", "disable", "run_now", "delete"] {
            let args = ["domain":"schedule", "action":action]
            XCTAssertFalse(IOSEditableTool.requiresConfirmation("data_manage", args))
            XCTAssertTrue(IOSEditableTool.allowsStandardAutoApprove("data_manage", args))
        }
        for (domain, action) in [("todo","reopen"), ("note","update"), ("bot","rename"), ("storyline","resume"),
                                 ("inbox","archive"), ("device","sync_now"), ("conversation","pin"),
                                 ("artifact","rename"), ("miniapp","data_write")] {
            XCTAssertTrue(IOSEditableTool.allowsStandardAutoApprove("data_manage", ["domain":domain, "action":action]))
        }
        for (domain, action) in [("todo","delete"), ("artifact","export"), ("recipe","enable"), ("unknown","update")] {
            XCTAssertFalse(IOSEditableTool.allowsStandardAutoApprove("data_manage", ["domain":domain, "action":action]))
        }
    }

    func testWakeDatesAndRequestIdentity() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let scheduler = IOSWakeScheduler(store: IOSWakeTaskStore(fileURL: file))
        let rt = try runtime(wake: scheduler)
        let source = pending("app_config", [:])
        let conversation = KotlinUuid.companion.random()
        for (run, time) in [("bad","never"),("a","2030-01-01T00:00:00.123Z"),("b","2030-01-01T00:00:00Z")] {
            let request = ChatPendingToolApproval(toolCall: source.toolCall, providerSetting: source.providerSetting,
                params: source.params, runId: run, startedAt: 1, inputDigest: "", conversationId: conversation,
                baseMessages: [IOSChatForegroundFixtures.userMessage("提醒我")])
            let input = IOSWorkspaceStore.json(["domain":"rules_automation","action":"upsert",
                "values":["prompt":"提醒我","event":"event","fire_at":time]])
            let output = await rt.executeEditable(request, input: input)
            XCTAssertEqual(ChatToolCallParsing.jsonObject(output)?["ok"] as? Bool, run != "bad", output)
        }
        XCTAssertEqual(Set(scheduler.store.tasks.map(\.requestID)), Set(["a:", "b:"].map { $0 + source.toolCall.toolCallId }))
        let task = try XCTUnwrap(scheduler.store.tasks.first { $0.sourceRunID == "a" })
        XCTAssertEqual(try XCTUnwrap(task.fireAt).timeIntervalSince1970, 1893456000.123, accuracy: 0.001)
    }

    private struct BackgroundExecutor: @unchecked Sendable {
        let base: any IOSToolExecutor
        func run(_ tool: UIMessagePart.Tool) async -> IOSAgentToolOutcome {
            await base.execute(tool: tool, isUserInitiated: false)
        }
    }

    func testBackgroundEditableCatalogAndPolicy() async throws {
        let rt = try runtime()
        let bridge = IOSChatBackgroundGenerationCoordinator.makeBackgroundToolExposureBridge(
            fullToolNames: Array(IOSEditableTool.names), handoffVisibleTools: IOSEditableTool.declarations)
        XCTAssertTrue(IOSEditableTool.names.isSubset(of: Set(bridge.fullToolDeclarations().map(\.name))))
        let params = IOSChatForegroundFixtures.makeParams(toolNames: [], tools: bridge.visibleTools())
        for managed in [false, true] {
            let policy = pending("app_config", [:], managed: managed)
            let executors = rt.backgroundToolExecutors(providerSetting: policy.providerSetting, params: params,
                runId: "r", executionPolicy: policy.executionPolicy)
            let read = pending("mcp_manage", ["action":"list"])
            let write = pending("app_config", ["action":"set","domain":"settings","values":["fontScale":1.2]])
            let draft = pending("composer_draft", ["action":"get"])
            for request in [read, write, draft] {
                let tool = request.toolCall
                let executor = try XCTUnwrap(executors[tool.toolName])
                let result = await BackgroundExecutor(base: executor).run(tool)
                if tool.toolName == "composer_draft" || (tool.toolName == "app_config" && !managed) {
                    guard case .denied(let reason) = result else { return XCTFail("Expected foreground") }
                    XCTAssertTrue(reason.contains("前台"))
                } else {
                    guard case .filled(let text) = result else { return XCTFail("Missing result") }
                    XCTAssertEqual(ChatToolCallParsing.jsonObject(text)?["ok"] as? Bool, true)
                }
            }
        }
    }

    func testMcpUpdateRefreshesToolsAndPreservesAuthentication() async throws {
        let rt = try runtime()
        try rt.mcpConfigStore.upsert(.sse(name: "site", url: "https://old.example", headers: ["Authorization":"fixture"]))
        await rt.mcpManager.syncAll()
        let bridge = IosToolExposureBridge(tools: IOSEditableTool.declarations)
        XCTAssertEqual(Set(IOSEditableTool.declarations.map(\.name)), IOSEditableTool.names)
        let args = ["action":"update", "name":"site", "url":"https://new.example"]
        let request = pending("mcp_manage", args, managed: false)
        guard case .waitingForApproval(.mcp) = await execute(rt, request) else { return XCTFail("missing card") }
        XCTAssertEqual(rt.mcpConfigStore.servers.first?.url, "https://old.example")
        _ = await rt.finishMcpApproval(pending: request, allow: true)
        let server = try XCTUnwrap(rt.mcpConfigStore.servers.first)
        XCTAssertEqual(server.url, "https://new.example")
        XCTAssertEqual(server.headers, ["Authorization":"fixture"])
        XCTAssertEqual(server.transportKey, "sse")
        XCTAssertTrue(server.enabled)
        XCTAssertEqual(rt.changedMcpServers, ["site"])
        rt.refreshEditableMcpCatalog(bridge, recipes: nil)
        XCTAssertTrue(bridge.visibleTools().contains { $0.name.hasSuffix("new_tool") }, "\(bridge.visibleTools().map(\.name))")
        XCTAssertFalse(bridge.fullToolDeclarations().contains { $0.name.hasSuffix("old_tool") })
        let output = try await rt.mcpManager.callTool(serverName: "site", toolName: "new_tool", arguments: [:])
        XCTAssertEqual(output, "https://new.example")
        let get = pending("mcp_manage", ["action":"get","name":"site"])
        let masked = await rt.executeEditable(get, input: get.toolCall.input)
        XCTAssertFalse(masked.contains("fixture"))
    }

    func testDiscoveryAndInputRedaction() throws {
        let rt = try runtime()
        let vm = ChatViewModel(settingsStore: rt.settingsStore, sharedSettings: rt.sharedSettings, autoGenerateResponses: false)
        vm.currentRun.state.messages = [IOSChatForegroundFixtures.userMessage("修改 MCP URL、语音设置，填写输入框，管理待办")]
        let params = vm.makeTextGenerationParams()
        XCTAssertTrue(IOSEditableTool.names.isSubset(of: Set(params.tools.map(\.name))))
        let names = ChatViewModel.firstRoundPassthroughToolNames(
            for: [IOSChatForegroundFixtures.userMessage("改 MCP URL、语音设置，填写输入框，管理待办")],
            availableToolNames: IOSEditableTool.names)
        XCTAssertEqual(Set(names), IOSEditableTool.names)
        for name in names { XCTAssertNotNil(IOSCapabilityRegistry.capability(forToolName: name)) }
        let input = #"{"values":{"api_key":"test-secret"},"headers":{"Authorization":"test-secret"},"url":"https://test.example/?key=test-secret"}"#
        XCTAssertFalse(IOSSecretArgumentRedaction.redactedArgumentsJSON(input).contains("test-secret"))
    }

    func testManagedJevEndpointSwitchAndReset() async throws {
        let rt = try runtime()
        let original = rt.sharedSettings.jevSettings.resolvedEndpoint
        let set = pending("app_config", ["action":"set", "domain":"jev", "values":["endpoint":"relay.example"]])
        guard case .completed = await execute(rt, set) else { return XCTFail("Unexpected address approval") }
        XCTAssertEqual(rt.sharedSettings.jevSettings.resolvedEndpoint?.host, "relay.example")
        let get = pending("app_config", ["action":"get", "domain":"jev"])
        guard case .completed = await execute(rt, get) else { return XCTFail("Address read paused") }
        let reset = pending("app_config", ["action":"set", "domain":"extensions", "values":["jev":["endpoint":""]]])
        guard case .completed = await execute(rt, reset) else { return XCTFail("Unexpected reset approval") }
        XCTAssertEqual(rt.sharedSettings.jevSettings.resolvedEndpoint, original)
    }

    func testManagedProviderAndSSHChangesStillPause() async throws {
        let rt = try runtime()
        var requests = IOSSSHKeyToolCatalog.highRiskToolNames.map { pending($0, ["id": "fixture"]) }
        requests.append(pending("ssh_profile_delete", ["id": "fixture"]))
        for key in ["host", "password", "private_key", "passphrase", "key_id", "clear_credential"] {
            requests.append(pending("ssh_profile_update", ["id": "fixture", key: "changed"]))
        }
        for key in ["api_key", "base_url"] {
            requests.append(pending("provider_config_apply", ["provider_id": "fixture", key: "changed"]))
        }
        for request in requests {
            guard case .waitingForApproval(.mcp) = await execute(rt, request) else {
                return XCTFail("Expected approval for \(request.toolCall.toolName)")
            }
            _ = await rt.finishMcpApproval(pending: request, allow: false)
        }
    }

    func testManagedControlBoundaries() {
        for (domain, action) in [("bot", "delete"), ("recipe", "update"), ("recipe", "rollback"),
                                 ("miniapp", "bind"), ("miniapp", "update"), ("miniapp", "rollback")] {
            XCTAssertFalse(IOSEditableTool.requiresConfirmation("data_manage", ["domain": domain, "action": action]))
        }
        for (domain, keys) in [
            ("sync", ["clipboard", "memory"]), ("jev", ["modes", "apiStyle", "endpoint"]),
            ("extensions", ["jev", "seatWebSearch", "pluginEnabled", "pluginEvent"]),
            ("settings", ["phoneApplications", "miniAppHostWrite", "miniAppHostContext", "miniAppSystemCapabilities"]),
            ("cloud", ["backgroundLookup"]), ("voice_tts", ["geminiLive"]), ("proactive", ["commitmentExtractionEnabled"])
        ] {
            for key in keys {
                XCTAssertFalse(IOSEditableTool.requiresConfirmation("app_config",
                    ["domain": domain, "action": "set", "values": [key: true]]), key)
            }
        }
        for key in ["api_key", "base_url", "credentials", "cloudAsrBaseUrl", "cloudAsrApiKey",
                    "cloudAsrLinkedProviderId", "authMode", "customHeaders", "customBodies", "provider", "execJavaScriptEnabled"] {
            XCTAssertTrue(IOSEditableTool.requiresConfirmation("app_config",
                ["domain": "cloud", "action": "set", "values": [key: true, "backgroundLookup": false]]), key)
        }
        XCTAssertTrue(IOSEditableTool.requiresConfirmation("app_config", ["domain": "ssh_hosts", "action": "set"]))
        XCTAssertTrue(IOSEditableTool.requiresConfirmation("app_config", ["domain": "providers", "action": "delete"]))
        for args: [String: Any] in [["action": "delete"], ["action": "update", "headers": [:]], ["action": "add", "url": ""]] {
            XCTAssertTrue(IOSEditableTool.requiresConfirmation("mcp_manage", args))
        }
        XCTAssertFalse(IOSEditableTool.requiresConfirmation("mcp_manage", ["action": "set_enabled", "enabled": true]))
    }

    func testPermissionDirectionUsesCurrentSettings() async throws {
        let rt = try runtime()
        let current: [String: Any] = ["mode": "dailyAuto", "autoApprovalGate": "active", "policies": ["test": "allowOncePerRun"]]
        func asks(_ values: [String: Any]) -> Bool {
            IOSEditableTool.requiresConfirmation("app_config", ["action": "set", "domain": "permissions", "values": values],
                                                permissions: current)
        }
        XCTAssertTrue(asks(["mode": "fullAutonomy"]))
        XCTAssertTrue(asks(["policies": ["test": "autoApprove"]]))
        XCTAssertTrue(asks(["autoApprovalGate": "off"]))
        XCTAssertTrue(asks(["autoApprovalGate": "shadow"]))
        XCTAssertTrue(asks(["smartRiskReview": false]))
        XCTAssertTrue(asks(["autoApproveHighRisk": true]))
        XCTAssertFalse(asks(["mode": "cautious", "smartRiskReview": true, "autoApproveHighRisk": false,
                             "policies": ["test": "askEveryTime"]]))
        rt.sharedSettings.defaults.set(true, forKey: "app.amber.ios.highRiskAutoApprove")
        let lower = pending("app_config", ["action": "set", "domain": "permissions", "values": ["mode": "dailyAuto"]])
        guard case .completed = await execute(rt, lower) else { return XCTFail("Tightening should run immediately") }
        XCTAssertEqual(rt.permissionConfig()["mode"] as? String, "dailyAuto")
    }

    func testManagedPermissionsAndDailyApproval() async throws {
        let rt = try runtime()
        let args: [String:Any] = ["action":"set","domain":"permissions","values":["mode":"fullAutonomy","autoApprovalGate":"off"]]
        let request = pending("app_config", args, managed: false)
        guard case .waitingForApproval(.mcp) = await execute(rt, request) else { return XCTFail("missing card") }
        let key = "app.amber.ios.highRiskAutoApprove"
        XCTAssertFalse(rt.sharedSettings.defaults.bool(forKey: key))
        let managed = pending("app_config", args)
        guard case .waitingForApproval = await execute(rt, managed) else { return XCTFail("missing explicit confirmation") }
        XCTAssertFalse(rt.sharedSettings.defaults.bool(forKey: key))
        _ = await rt.finishMcpApproval(pending: managed, allow: true)
        XCTAssertTrue(rt.sharedSettings.defaults.bool(forKey: key))
        let read = pending("app_config", ["action":"get","domain":"permissions"], managed: false)
        guard case .completed = await execute(rt, read) else { return XCTFail("read paused") }
        let draft = pending("composer_draft", ["action":"set","text":"hello","submit":true], managed: false)
        guard case .waitingForApproval(.mcp) = await execute(rt, draft) else { return XCTFail("submit without card") }
    }

    func testProviderKeyRoundTripAndDelete() async throws {
        let rt = try runtime()
        let secret = "unit-only-4567890-1234567"
        let create = pending("app_config", ["domain":"providers","action":"upsert",
            "values":["name":"Fixture","base_url":"https://model.example/v1","api_key":secret]])
        guard case .waitingForApproval = await execute(rt, create) else { return XCTFail("missing credential confirmation") }
        _ = await rt.finishMcpApproval(pending: create, allow: true)
        let id = try XCTUnwrap(rt.sharedSettings.snapshot.providers.first(where: { $0.name == "Fixture" })?.id.description())
        var args: [String:Any] = ["domain":"providers","action":"get","id":id]
        let masked = await rt.executeEditable(create, input: IOSWorkspaceStore.json(args))
        XCTAssertFalse(masked.contains(secret))
        args["include_secrets"] = true
        XCTAssertTrue(masked.contains("credentialRef"))
        guard case .completed = await execute(rt, pending("app_config", args)) else { return XCTFail("managed paused") }
        let raw = await rt.executeEditable(create, input: IOSWorkspaceStore.json(args))
        XCTAssertFalse(raw.contains(secret))
        _ = await execute(rt, pending("app_config", ["action":"set","domain":"providers","id":id,"values":["name":"Updated"]]))
        XCTAssertTrue(rt.sharedSettings.snapshot.providers.contains { $0.name == "Updated" })
        let delete = pending("app_config", ["action":"delete","domain":"providers","id":id])
        guard case .waitingForApproval = await execute(rt, delete) else { return XCTFail("expected confirmation") }
        _ = await rt.finishMcpApproval(pending: delete, allow: true)
        XCTAssertFalse(rt.sharedSettings.snapshot.providers.contains { $0.id.description() == id })
    }

    func testSSHProfileNeverReturnsSecretEvenForExplicitRead() async throws {
        let rt = try runtime()
        let args: [String:Any] = ["domain":"ssh_hosts","action":"upsert",
            "values":["name":"fixture","username":"tester","host":"test.invalid","password":"fixture-secret"]]
        let create = pending("app_config", args)
        guard case .waitingForApproval = await execute(rt, create) else { return XCTFail("expected confirmation") }
        _ = await rt.finishMcpApproval(pending: create, allow: true)
        let id = try XCTUnwrap(rt.settingsStore.sshProfiles.first?.id)
        defer { try? rt.settingsStore.deleteSSHProfile(id: id) }
        var read = pending("app_config", ["domain":"ssh_hosts","action":"get","id":id])
        let masked = await rt.executeEditable(read, input: read.toolCall.input)
        XCTAssertFalse(masked.contains("fixture-secret"))
        read = pending("app_config", ["domain":"ssh_hosts","action":"get","id":id,"include_secrets":true])
        let raw = await rt.executeEditable(read, input: read.toolCall.input)
        XCTAssertFalse(raw.contains("fixture-secret"))
        let delete = pending("app_config", ["domain":"ssh_hosts","action":"delete","id":id])
        guard case .waitingForApproval = await execute(rt, delete) else { return XCTFail("expected confirmation") }
        _ = await rt.finishMcpApproval(pending: delete, allow: true)
        XCTAssertTrue(rt.settingsStore.sshProfiles.isEmpty)
    }

    func testPhoneControlDriverSettings() async throws {
        let suite = "driver.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let rt = try runtime(phoneDefaults: defaults)
        XCTAssertEqual(rt.phoneControl.driver, .mainLLM)

        let saved = try await configure(rt, "settings", [
            "phoneControlDriver": "decision_first", "jevPhoneActionsMode": "active",
            "jevPhoneVerificationMode": "shadow", "jevPhoneScreenshotsEnabled": true,
            "jevPhoneContentEnabled": false
        ])
        XCTAssertEqual(saved["ok"] as? Bool, true)
        XCTAssertEqual(saved["effective"] as? String, "next_plan")
        XCTAssertFalse(rt.phoneControl.enabled)
        XCTAssertEqual(defaults.string(forKey: "app.amber.ios.phoneControl.driver.v1"), "decision_first")
        let restored = IOSPhoneControlController(defaults: defaults, credentials: MemoryPairingStore(data: nil),
                                                 localTunnel: PhoneControlTunnelStub())
        XCTAssertEqual(restored.driver, .decisionFirst)
        let settings = IOSSharedSettingsStore.loadPersistedJevSettings(defaults: defaults)
        XCTAssertEqual(settings.mode(for: .phoneActions), .active)
        XCTAssertEqual(settings.mode(for: .phoneVerification), .shadow)
        XCTAssertEqual(settings.allowedScopes(for: .phoneActions), [.selectedTaskText, .phoneScreenshots])
        XCTAssertEqual(settings.allowedScopes(for: .phoneVerification), [.selectedTaskText, .phoneContent])
        let request = pending("app_config", ["action": "get", "domain": "settings"])
        let raw = await rt.executeEditable(request, input: request.toolCall.input)
        let values = try XCTUnwrap(ChatToolCallParsing.jsonObject(raw)?["values"] as? [String: Any])
        XCTAssertEqual(values["phoneControlDriver"] as? String, "decision_first")
        XCTAssertEqual(values["jevPhoneScreenshotsEnabled"] as? Bool, true)
        XCTAssertEqual(values["jevPhoneVerificationScreenshotsEnabled"] as? Bool, false)
        XCTAssertNil(values["api_key"])

        let status = rt.dispatchRuntimeStatusToolCall(pending("runtime_status", [:]).toolCall)
        let runtime = try XCTUnwrap(ChatToolCallParsing.jsonObject(status)?["runtime"] as? [String: Any])
        let driver = try XCTUnwrap(runtime["phone_control_driver"] as? [String: Any])
        XCTAssertEqual(driver["preferred"] as? String, "decision_first")
        XCTAssertEqual(driver["effective"] as? String, "main_llm")
        XCTAssertEqual(driver["fallback_reason"] as? String, "model_unconfigured")
        let preflight = IOSPhoneControlToolExecutor.preflightJSON(controller: restored)
        let readOnlyDriver = try XCTUnwrap(ChatToolCallParsing.jsonObject(preflight)?["phone_control_driver"] as? [String: Any])
        XCTAssertEqual(driver as NSDictionary, readOnlyDriver as NSDictionary)
        XCTAssertNil(restored.ownerRunID)

        let invalid: [[String: Any]] = [
            ["phoneControlDriver": "auto", "jevPhoneActionsMode": "off"],
            ["phoneControlDriver": "main_llm", "jevPhoneVerificationMode": "invalid"],
            ["phoneControlDriver": "main_llm", "jevPhoneScreenshotsEnabled": 1],
            ["phoneControlDriver": "main_llm", "api_key": "invalid"]
        ]
        for patch in invalid {
            let result = try await configure(rt, "settings", patch)
            XCTAssertEqual(result["ok"] as? Bool, false)
            XCTAssertEqual(rt.phoneControl.driver, .decisionFirst)
            XCTAssertEqual(rt.sharedSettings.jevSettings.revision, settings.revision)
        }
        let managed = pending("app_config", [
            "domain": "settings", "action": "set", "values": ["phoneControlDriver": "main_llm"]
        ])
        guard case .completed = await execute(rt, managed) else { return XCTFail("手机主导方式不应要求托管用户审批") }
        XCTAssertEqual(rt.phoneControl.driver, .mainLLM)
        XCTAssertEqual(rt.sharedSettings.jevSettings.revision, settings.revision)
    }

    func testPhoneControlDriverFallback() {
        var settings = IOSJevSettings()
        func route(_ key: Bool? = true, cooldown: TimeInterval? = nil, paused: Bool = false) -> IOSPhoneDriverRoute {
            IOSPhoneDriverRoute(preferred: .decisionFirst, settings: settings, keyConfigured: key,
                                coordinator: (cooldown, paused))
        }
        XCTAssertEqual(route().fallbackReason, "phone_actions_inactive")
        settings.setMode(.active, for: .phoneActions)
        XCTAssertEqual(route().fallbackReason, "model_unconfigured")
        settings.setPinnedModelVersion("jev-1.14.0")
        XCTAssertEqual(route(nil).fallbackReason, "credential_unchecked")
        XCTAssertEqual(route(false).fallbackReason, "missing_key")
        XCTAssertEqual(route(paused: true).fallbackReason, "auth_paused")
        XCTAssertEqual(route(cooldown: 12).effective, .mainLLM)
        XCTAssertEqual(route(cooldown: 12).preferred, .decisionFirst)
        XCTAssertEqual(route().effective, .decisionFirst)
        settings.setScopes([.phoneScreenshots, .phoneContent], for: .phoneActions)
        XCTAssertEqual(route().fallbackReason, "missing_scopes")
        XCTAssertEqual(route().effective, .mainLLM)
    }

    func testSettingsAndVoiceUseLivePreferences() async throws {
        let rt = try runtime()
        _ = await execute(rt, pending("app_config", ["action":"set","domain":"settings","values":["replyDeliveryMode":"segmented","fontScale":1.1]]))
        XCTAssertEqual(rt.sharedSettings.defaults.string(forKey: IOSDisplayPreferenceKeys.replyDeliveryMode), "segmented")
        XCTAssertEqual(rt.sharedSettings.defaults.double(forKey: IOSDisplayPreferenceKeys.fontScale), 1.1)
        _ = await execute(rt, pending("app_config", ["action":"set","domain":"voice_tts","values":["systemSpeechSpeed":1.2]]))
        XCTAssertEqual(rt.sharedSettings.voiceSettings.systemSpeechSpeed, 1.2)
    }

    func testReadoutMemorySearchModelsAndCompatibilityGates() async throws {
        let rt = try runtime()
        let defaults = rt.sharedSettings.defaults
        func set(_ domain: String, _ values: [String: Any]) async throws -> [String: Any] {
            let request = pending("app_config", ["action": "set", "domain": domain, "values": values])
            let result = await rt.executeEditable(request, input: request.toolCall.input)
            return try XCTUnwrap(ChatToolCallParsing.jsonObject(result))
        }
        let result = try await set("voice_tts", ["autoReadout": true, "speakerPrivacy": true])
        XCTAssertEqual(result["effective"] as? String, "immediate")
        XCTAssertEqual((result["after"] as? [String: Any])?["speakerPrivacy"] as? Bool, true)
        let mode = try XCTUnwrap(RingSpeechPolicy.Mode(rawValue: defaults.string(forKey: RingSpeechPolicy.modeKey) ?? ""))
        XCTAssertEqual(RingSpeechPolicy.output(mode, headphones: false, background: true), .notice)
        _ = try await set("voice_tts", ["autoReadout": false])
        XCTAssertEqual(defaults.string(forKey: RingSpeechPolicy.modeKey), RingSpeechPolicy.Mode.off.rawValue)
        _ = try await set("voice_tts", ["autoReadout": true])
        XCTAssertEqual(defaults.string(forKey: RingSpeechPolicy.modeKey), mode.rawValue)
        let gate = try await set("settings", ["mcp": false, "fontScale": 1.23])
        XCTAssertEqual(gate["status"] as? String, "unsupported")
        XCTAssertNil(defaults.object(forKey: IOSDisplayPreferenceKeys.fontScale))
        let search = try await set("search", ["enableWebSearch": true, "searchResultSize": 6])
        XCTAssertEqual(search["ok"] as? Bool, true)
        XCTAssertEqual(rt.sharedSettings.searchResultSize, 6)
        let memory = try await set("memory", ["core": false, "longTerm": true])
        XCTAssertEqual(memory["ok"] as? Bool, true)
        XCTAssertFalse(rt.sharedSettings.agentRuntime.enableCoreMemory)
        let provider = rt.sharedSettings.addProvider(IosSettingsMutations.shared.buildOpenAIProvider(
            name: "Reasoning", apiKey: "fixture", baseUrl: "https://example.invalid/v1", modelName: "Test", modelId: "gpt-5.4"))
        let model = try XCTUnwrap(provider.models.first)
        rt.sharedSettings.setCompressModelId(model.id.description())
        let saved = try await set("models", ["reasoning": ["voice": "follow", "compression": "low"]])
        XCTAssertEqual(saved["ok"] as? Bool, true)
        XCTAssertEqual(TaskModelSlot.compression.level(settings: rt.sharedSettings.snapshot, model: model,
            provider: provider, defaults: defaults), .low)
        XCTAssertEqual(defaults.string(forKey: TaskModelSlot.compression.key), "low")
        defaults.set("invalid", forKey: TaskModelSlot.voiceModelKey)
        let follow = try await set("models", ["slot":"voice","model_id":""])
        XCTAssertEqual(follow["ok"] as? Bool, true)
        XCTAssertNil(defaults.object(forKey: TaskModelSlot.voiceModelKey))
        XCTAssertFalse(IOSEditableTool.requiresConfirmation("app_config", ["action":"set","domain":"sync","values":["memory":true]]))
        XCTAssertFalse(IOSEditableTool.declarations.contains { $0.parametersJsonSchema()?.contains("include_secrets") == true })
    }

    func testDataLifecycleAndArchivedTodoWireRoundTrip() async throws {
        let rt = try runtime()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let todos = PersonalTodoStore(storageFileURL: root.appendingPathComponent("todos"))
        let notes = AgentNotesStore(storageFileURL: root.appendingPathComponent("notes"))
        let bots = SpecialistBotStore(storageURL: root.appendingPathComponent("bots"), userDefaults: rt.sharedSettings.defaults)
        let gateway = MacGatewayStore(defaults: rt.sharedSettings.defaults)
        func manage(_ domain: String, _ action: String, _ id: String, _ values: [String: Any] = [:]) async throws {
            let args: [String: Any] = ["action": action, "domain": domain, "id": id, "values": values]
            let result = try await rt.manageData(action, args, pending("data_manage", args),
                                                 todos: todos, notes: notes, bots: bots, gateway: gateway)
            XCTAssertEqual(result["ok"] as? Bool, true, String(describing: result))
        }
        let todo = try todos.add(title: "first")
        try await manage("todo","update",todo.id,["title":"edited"])
        try await manage("todo","pin",todo.id)
        try await manage("todo","archive",todo.id)
        XCTAssertTrue(todos.list().isEmpty)
        let peer = PersonalTodoStore(storageFileURL: nil)
        try peer.mergeSyncedItems(todos.exportSyncItems(deviceId: "one"))
        let archived = try XCTUnwrap(peer.findById(todo.id))
        XCTAssertTrue(archived.archived)
        XCTAssertTrue(archived.pinned)
        XCTAssertFalse(archived.isDoneBucket)
        XCTAssertEqual(archived.title, "edited")
        let wire = try XCTUnwrap(peer.exportSyncItems(deviceId: "two").first)
        XCTAssertEqual(wire.status, "archived")
        XCTAssertNil(wire.deletedAtMs)
        try await manage("todo","unarchive",todo.id)
        _ = todos.setCompleted(id: todo.id, completed: true)
        try await manage("todo","reopen",todo.id)
        XCTAssertEqual(todos.list().first?.isDoneBucket, false)
        try await manage("todo","delete",todo.id)
        XCTAssertNotNil(todos.exportSyncItems(deviceId: "one").first?.deletedAtMs)
        let note = try notes.add(title: "hello", body: "fixture", authorName: "author")
        try await manage("note","archive",note.id)
        try await manage("note","unarchive",note.id)
        XCTAssertTrue(notes.listActive().first?.read == true)
        XCTAssertTrue(notes.state.archivedCloudSignalIds.isEmpty)
        let bot = try bots.create(name: "fixture", instructions: "role")
        try await manage("bot","rename",bot.id,["name":"assistant"])
        try await manage("bot","archive",bot.id)
        XCTAssertTrue(bots.list().isEmpty)
        XCTAssertEqual(bots.memoryAgentId(for: bot.conversationId), "bot:" + bot.id)
        try await manage("bot","unarchive",bot.id)
        XCTAssertEqual(bots.list().first?.name, "assistant")
        try await manage("device","sync_status","")
        let clear = pending("data_manage", ["action":"clear","domain":"note"])
        guard case .waitingForApproval = await execute(rt, clear) else { return XCTFail("clear must be confirmed") }
        _ = await rt.finishMcpApproval(pending: clear, allow: false)
    }

    func testExtensionsUsePluginEventsAndLiveModelSettingsWithoutReadingKV() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let rt = try runtime(root: root)
        let store = rt.pluginToolService.pluginStore
        let manifest = #"{"id":"pulse","name":"Pulse","triggers":[{"id":"tick","kind":"heartbeat","entry":"triggers/check.js"}]}"#
        _ = try store.applyPlugin(files: ["plugin.json": Data(manifest.utf8), "triggers/check.js": Data("return null;".utf8)])
        let kv = IOSPluginKVStore(baseDirectory: root, pluginId: "pulse")
        XCTAssertNil(kv.set(key: "credential", valueJSON: #""fixture-no-return""#))
        let council = IOSCouncilRoomSettingsStore(userDefaults: rt.sharedSettings.defaults)
        let context = pending("app_config", [:])
        let config: [String: Any] = ["dynamicSubAgents": true, "subAgentMaxConcurrentRuns": 3, "subAgentTimeoutMinutes": 7,
                                     "dynamicSeatGeneration": false, "councilLimits": ["defaultRounds": 3]]
        let result = try await rt.extensionConfig("set", ["values": config], context, council: council)
        XCTAssertEqual(result["ok"] as? Bool, true)
        XCTAssertEqual(rt.sharedSettings.subAgentMaxConcurrentRuns, 3)
        XCTAssertEqual(rt.sharedSettings.subAgentTimeoutMinutes, 7)
        XCTAssertTrue(rt.sharedSettings.allowsDynamicSubAgents)
        XCTAssertFalse(council.dynamicSeatGeneration)
        XCTAssertEqual(IOSCouncilRoomSettingsStore(userDefaults: rt.sharedSettings.defaults).settings.limits.defaultRounds, 3)
        let args: [String: Any] = ["domain":"extensions", "id":"pulse", "values":["pluginEvent":["trigger_id":"tick", "interval_minutes":10]]]
        let changed = try await rt.appConfig("set", args, context)
        XCTAssertEqual(changed["ok"] as? Bool, true)
        XCTAssertEqual(try store.eventStates().first?.intervalMinutes, 10)
        XCTAssertFalse(IOSWorkspaceStore.json(changed).contains("fixture-no-return"))
        let absent = try await rt.appConfig("set", ["domain":"extensions","id":"pulse","values":["credentialSlots":["secret"]]], context)
        XCTAssertEqual(absent["status"] as? String, "unsupported")
        let disable: [String: Any] = ["domain":"extensions","id":"pulse","action":"set","values":["pluginEnabled":false]]
        let request = pending("app_config", disable)
        let output = await rt.executeEditable(request, input: request.toolCall.input)
        XCTAssertEqual(ChatToolCallParsing.jsonObject(output)?["ok"] as? Bool, true, output)
        XCTAssertFalse(store.isPluginEnabled(id: "pulse"))
        XCTAssertFalse(output.contains("fixture-no-return"))
    }

    func testP1DataActionsRequireForegroundAndClearOnlyCompleted() async throws {
        let rt = try runtime()
        let todos = PersonalTodoStore(storageFileURL: nil)
        let keep = try todos.add(title: "keep")
        let done = try todos.add(title: "done", kind: .done)
        let archived = try todos.add(title: "archived", kind: .done)
        _ = try todos.update(id: archived.id, archived: true)
        for (domain, action) in [("todo","clear_completed"), ("device","unpair"), ("device","revoke"),
                                 ("conversation","delete"), ("artifact","delete"), ("miniapp","delete"), ("note","clear")] {
            let args = ["domain":domain, "action":action]
            XCTAssertTrue(IOSEditableTool.requiresConfirmation("data_manage", args))
            let request = pending("data_manage", args)
            let direct = await rt.executeEditable(request, input: request.toolCall.input)
            XCTAssertEqual(ChatToolCallParsing.jsonObject(direct)?["status"] as? String, "requires_user_action")
            guard case .waitingForApproval(.mcp(let prompt)) = await execute(rt, request) else { return XCTFail(action) }
            XCTAssertFalse(ChatRunApprovalSession.allowsRemoteApproval(.mcp(prompt)))
            _ = await rt.finishMcpApproval(pending: request, allow: false)
        }
        let args = ["domain":"todo","action":"clear_completed"]
        let result = try await rt.manageData("clear_completed", args, pending("data_manage", args), todos: todos)
        XCTAssertEqual(result["cleared"] as? Int, 1)
        XCTAssertNotNil(todos.findById(keep.id))
        XCTAssertNotNil(todos.findById(archived.id))
        XCTAssertNotNil(todos.state.deletedTimestamps[done.id])
        XCTAssertNil(todos.state.deletedTimestamps[archived.id])
    }

    func testLocalRevocationAndUnpairAreScopedToMatchedSlot() async throws {
        let rt = try runtime()
        let gateway = MacGatewayStore(defaults: rt.sharedSettings.defaults, loadToken: { _ in nil },
                                      saveToken: { _, _ in false }, deleteToken: { _ in })
        gateway.deviceToolConsent.clipboard = true
        gateway.deviceToolConsent.calendar = true
        let context = pending("data_manage", [:])
        let revoke: [String: Any] = ["domain":"device","id":"local","values":["scope":"clipboard"]]
        let result = try await rt.manageData("revoke", revoke, context, gateway: gateway)
        XCTAssertEqual(result["ok"] as? Bool, true)
        XCTAssertFalse(gateway.deviceToolConsent.clipboard)
        XCTAssertTrue(gateway.deviceToolConsent.calendar)
        gateway.setShareLiveDevicePresence(true)
        let status: [String: Any] = ["domain":"device","id":"local","values":["scope":"deviceStatus"]]
        let disabled = try await rt.manageData("revoke", status, context, gateway: gateway)
        XCTAssertEqual(disabled["before"] as? Bool, true)
        XCTAssertFalse(gateway.shareLiveDevicePresenceEnabled)
        let connection = MacGatewayConnection(gatewayId: "fixture", name: "mac", addrs: ["localhost"],
                                              port: 443, fingerprint: "fp", deviceId: "own")
        let client = MacGatewayClient(addrs: ["localhost"], port: 443, fingerprint: "fp", token: "fixture",
            transport: { request, _ in
                XCTAssertEqual(request.url?.path, "/v1/unpair")
                XCTAssertEqual(request.httpMethod, "POST")
                return (Data("{}".utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            })
        gateway.configureForTesting(role: .mac, connection: connection, client: client)
        var unpair: [String: Any] = ["domain":"device","id":"other","values":["role":"mac"]]
        let wrong = try await rt.manageData("unpair", unpair, context, gateway: gateway)
        XCTAssertEqual(wrong["status"] as? String, "not_found")
        XCTAssertTrue(gateway.hasMacConnection)
        unpair["id"] = "own"
        let removed = try await rt.manageData("unpair", unpair, context, gateway: gateway)
        XCTAssertEqual(removed["ok"] as? Bool, true)
        XCTAssertFalse(gateway.hasMacConnection)
    }

    func testDraftWaitsForOwningRunAndDoesNotSubmitEditedText() async throws {
        let rt = try runtime()
        let vm = ChatViewModel(settingsStore: rt.settingsStore, sharedSettings: rt.sharedSettings, autoGenerateResponses: false)
        rt.editComposer = { try vm.editAgentDraft($0, runID: $1) }
        let state = vm.currentRun.state
        _ = await execute(rt, pending("composer_draft", ["action":"set","text":"one","focus":true], managed:false))
        XCTAssertEqual(state.agentFocusRequest, true)
        _ = try vm.editAgentDraft(["action":"append","text":" two"], runID:"r")
        XCTAssertEqual(try vm.editAgentDraft(["action":"get"], runID:"r")["text"] as? String, "one two")
        _ = try vm.editAgentDraft(["action":"clear"], runID:"r")
        XCTAssertEqual(vm.inputText, "")
        _ = try vm.editAgentDraft(["action":"set","text":"old","submit":true], runID:"r")
        vm.settleAgentDraft(state, runID: "r", completed: false)
        XCTAssertNil(state.queuedDraft)
        XCTAssertEqual(vm.inputText, "old")
        _ = try vm.editAgentDraft(["action":"get","submit":true], runID:"r")
        vm.inputText = "edited"
        XCTAssertNil(state.queuedDraft)
        _ = await execute(rt, pending("composer_draft", ["action":"set","text":"send later","submit":true]))
        vm.settleAgentDraft(state, runID: "other", completed: true)
        XCTAssertNotNil(state.queuedDraft)
        XCTAssertFalse(vm.messages.contains { $0.toText() == "send later" })
        vm.settleAgentDraft(state, runID: "r", completed: true)
        await Task.yield()
        XCTAssertTrue(vm.messages.contains { $0.role == .user && $0.toText() == "send later" })
        XCTAssertTrue(vm.inputText.isEmpty)
    }
}

private final class EditableClient: IOSMcpClienting {
    var endpoint = ""
    func connect(config: IOSMcpServerConfig) async throws -> Bool {
        endpoint = config.url
        return config.headers["Authorization"] == "fixture"
    }
    func listTools() async throws -> [IOSMcpTool] {
        [IOSMcpTool(name: endpoint.contains("new") ? "new_tool" : "old_tool", description: nil)]
    }
    func callTool(name: String, arguments: [String:Any]) async throws -> String { endpoint }
    func disconnect() {}
}

extension IOSEditableToolTests {
    private func configure(_ runtime: ChatToolRuntime, _ domain: String, _ values: [String: Any],
                           id: String? = nil) async throws -> [String: Any] {
        var args: [String: Any] = ["action": "set", "domain": domain, "values": values]
        args["id"] = id
        let request = pending("app_config", args)
        let json = await runtime.executeEditable(request, input: request.toolCall.input, confirmed: true)
        return try XCTUnwrap(ChatToolCallParsing.jsonObject(json))
    }

    func testPersonalDataRedactsBeforeEncodingAndKeepsSource() async throws {
        let rt = try runtime()
        let todos = PersonalTodoStore(storageFileURL: nil)
        let item = try todos.add(title: "token=sampleValue", note: "-----BEGIN RSA PRIVATE KEY-----\npartialKey")
        let args = ["action":"list", "domain":"todo"]
        let result = try await rt.manageData("list", args, pending("data_manage", args), todos: todos)
        let text = IOSWorkspaceStore.json(result)
        XCTAssertFalse(text.contains("sampleValue"))
        XCTAssertFalse(text.contains("partialKey"))
        XCTAssertEqual(result["count"] as? Int, 1)
        XCTAssertEqual(todos.findById(item.id)?.title, item.title)
        XCTAssertEqual(IOSCredentialRedactor.redactCredentials(item.note), IOSCredentialRedactor.redactionMask)
        XCTAssertTrue(IOSEditableTool.requiresConfirmation("data_manage", ["action":"delete", "domain":"miniapp"]))
    }

    func testRestoringAgedSuggestionAtCapacityKeepsItAndNoTombstone() throws {
        var now: Int64 = 1_800_000_000_000
        let todos = PersonalTodoStore(storageFileURL: nil, clock: { now })
        let old = try todos.add(title: "保留旧建议", kind: .suggested)
        _ = try todos.update(id: old.id, archived: true)
        now += 8 * 86_400_000
        for i in 0..<20 { _ = try todos.add(title: "新建议 \(i)", kind: .suggested) }
        let restored = try todos.update(id: old.id, archived: false)
        XCTAssertEqual(restored?.archived, false)
        XCTAssertEqual(todos.list().count, 21)
        XCTAssertFalse(todos.exportSyncItems(deviceId: "a").contains { $0.deletedAtMs != nil })
    }

    func testNewerRemoteReminderClearAndEqualTimestampFallback() throws {
        let store = PersonalTodoStore(storageFileURL: nil)
        let todo = try store.add(title: "同步提醒", remindAtMs: 1_900_000_000_000)
        func merge(_ time: Int64) throws {
            try store.mergeSyncedItems([IOSSyncTodoItem(id: todo.id, title: todo.title, notes: nil, status: "open",
                dueAtMs: nil, remindAtMs: nil, priority: nil, sourceDeviceId: "other", updatedAtMs: time, deletedAtMs: nil)])
        }
        try merge(todo.updatedAtMs)
        XCTAssertEqual(store.findById(todo.id)?.remindAtMs, todo.remindAtMs)
        try merge(todo.updatedAtMs + 1)
        XCTAssertNil(store.findById(todo.id)?.remindAtMs)
    }

    func testVoiceEndpointCannotReusePreviousKey() async throws {
        let rt = try runtime()
        for key in ["provider", "linkedChatProviderId", "baseUrl"] {
            XCTAssertTrue(IOSEditableTool.requiresConfirmation("app_config", [
                "domain":"voice_tts", "action":"set", "values":["profile":[key:"other"]]]))
        }
        var profile = TtsEngineProfile.systemDefault()
        profile.id = "custom"
        profile.provider = .openaiCompatible
        profile.baseUrl = "https://a.invalid"
        let stored = try XCTUnwrap(rt.sharedSettings.upsertTtsProfile(profile, apiKey: "fixture-old"))
        let patch = ["baseUrl":"https://b.invalid"]
        let result = try await configure(rt, "voice_tts", ["profile":patch], id: profile.id)
        XCTAssertEqual(result["ok"] as? Bool, false)
        XCTAssertEqual(rt.sharedSettings.voiceSettings.profiles.first, stored)
        let changed = try await configure(rt, "voice_tts", ["profile":patch, "api_key":"fixture-new"], id: profile.id)
        XCTAssertEqual(changed["ok"] as? Bool, true)
        let updated = try XCTUnwrap(rt.sharedSettings.voiceSettings.profiles.first)
        XCTAssertEqual(rt.sharedSettings.resolvedTtsApiKey(for: updated), "fixture-new")
        XCTAssertFalse(IOSWorkspaceStore.json(changed).contains("fixture-new"))
    }

    func testVoicePersonaAndDashScopePartialUpdatesAndExplicitConcurrency() async throws {
        let rt = try runtime()
        let dash = ["model": DashScopeVoiceOptions.liveModel, "voice": "zhixia", "workspaceID": "workspace",
                    "vad": "server_vad", "region": "ap-southeast-1"]
        let persona = RingSpeechPolicy.Persona.neutral.rawValue
        let result = try await configure(rt, "voice_tts", ["personaKey": persona, "dashScopeVoice": dash])
        XCTAssertEqual(result["ok"] as? Bool, true)
        XCTAssertEqual(result["effective"] as? String, "next_call")
        XCTAssertEqual(rt.sharedSettings.defaults.string(forKey: RingSpeechPolicy.personaKey), persona)
        let partial = try await configure(rt, "voice_tts", ["dashScopeVoice": ["voice": "yunshu"]])
        XCTAssertEqual(partial["ok"] as? Bool, true)
        let saved = rt.sharedSettings.voiceSettings.dashScopeVoice
        XCTAssertEqual(saved.effectiveVoice, "yunshu")
        XCTAssertEqual(saved.vad, .server)
        XCTAssertEqual(DashScopeRealtimeWire.workspaceHost(saved), "workspace.ap-southeast-1.maas.aliyuncs.com")
        for invalid in [["region": "wrong"], ["vad": "bad"], ["api_key": "secret-fixture"]] {
            let failed = try await configure(rt, "voice_tts", ["personaKey": RingSpeechPolicy.Persona.always.rawValue, "dashScopeVoice": invalid])
            XCTAssertEqual(failed["ok"] as? Bool, false)
            XCTAssertFalse(IOSWorkspaceStore.json(failed).contains("secret-fixture"))
            XCTAssertEqual(rt.sharedSettings.voiceSettings.dashScopeVoice, saved)
            XCTAssertEqual(rt.sharedSettings.defaults.string(forKey: RingSpeechPolicy.personaKey), persona)
        }
        let limit = try await configure(rt, "execution", ["subAgentMaxConcurrentRuns": 2])
        XCTAssertEqual(limit["ok"] as? Bool, true)
        XCTAssertTrue(rt.sharedSettings.hasConfiguredSubAgentLimit)
    }

    func testCloudTimeFieldsUseConnectedProactivePatch() async throws {
        let rt = try runtime()
        let gateway = MacGatewayStore(defaults: rt.sharedSettings.defaults)
        let connection = MacGatewayConnection(gatewayId: "fixture", name: "cloud", addrs: ["example.invalid"],
            port: 443, fingerprint: "fp", deviceId: "d")
        let patch = ["quietHoursStart": "23:12", "quietHoursEnd": "07:12", "pulseTime": "08:45"]
        let args: [String: Any] = ["domain": "proactive", "action": "set", "values": patch]
        let request = pending("app_config", args)
        let offline = try await rt.appConfig("set", args, request, gateway: gateway)
        XCTAssertEqual(offline["status"] as? String, "requires_user_action")
        let patched = expectation(description: "PATCH time fields")
        let client = MacGatewayClient(addrs: ["example.invalid"], port: 443, fingerprint: "fp", token: "fixture",
            transport: { request, _ in
                if request.httpMethod == "PATCH" {
                    patched.fulfill()
                    XCTAssertEqual(request.url?.path, "/v2/proactive/restraint")
                    XCTAssertEqual(try JSONDecoder().decode([String: String].self, from: XCTUnwrap(request.httpBody)), patch)
                } else { XCTAssertEqual(request.url?.path, "/v2/proactive/summary") }
                return (try JSONEncoder().encode(["restraint": patch]), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            })
        gateway.configureForTesting(connection: connection, client: client)
        let result = try await rt.appConfig("set", args, request, gateway: gateway)
        XCTAssertEqual(result["ok"] as? Bool, true)
        XCTAssertEqual(result["after"] as? [String: String], patch)
        await fulfillment(of: [patched], timeout: 1)
    }

    func testInvalidVoiceSettingsAndKeychainFailureAreAtomic() async throws {
        let rt = try runtime(failKeychain: true)
        let before = rt.sharedSettings.voiceSettings
        let invalid: [[String: Any]] = [["systemSpeechSpeed":2.1], ["activeTtsProfileId":"missing"],
            ["cloudAsrLinkedProviderId":"missing"], ["systemSpeechSpeed":1.2, "cloudAsrApiKey":"fixture"]]
        for values in invalid {
            let result = try await configure(rt, "voice_tts", values)
            XCTAssertEqual(result["ok"] as? Bool, false)
            XCTAssertEqual(rt.sharedSettings.voiceSettings, before)
        }
    }

    func testAutomationChatCapabilitySelection() async throws {
        let rt = try runtime()
        let settings = rt.sharedSettings
        let provider = settings.addProvider(IosSettingsMutations.shared.buildBlankOpenAIProvider(
            name: "Automation", apiKey: "fixture", baseUrl: "https://example.invalid/v1"))
        let flashIDs = ["k3.2-flash", "kimi-k3.2-flash", "kimi-3.2-flash", "moonshot/k3.2-flash", "moonshot/kimi-3.2-flash"]
        let ids = flashIDs + ["unlisted-chat", "qwen-mt", "qwen-mt-plus"]
        let configured = try XCTUnwrap(settings.mergeProviderChatModels(providerId: provider.id.description(),
            models: ids.map { (modelId: $0, displayName: $0) }))
        let view = ModelDefaultsView(settingsStore: SettingsStore(userDefaults: settings.defaults), sharedSettings: settings)
        func options() -> [String] {
            view.modelOptions(type: .chat, keeping: nil, requiringTools: true).map(\.modelId)
        }
        XCTAssertEqual(configured.models.count, ids.count)
        for model in configured.models {
            let id = model.id.toHexDashString()
            let allowed = !model.modelId.hasPrefix("qwen-mt")
            XCTAssertEqual(options().contains(model.modelId), allowed)
            let result = try await configure(rt, "models", ["slot":"automation", "model_id":id])
            XCTAssertEqual(result["ok"] as? Bool, allowed, model.modelId)
            guard allowed else { continue }
            let route = try XCTUnwrap(settings.automationRoute())
            XCTAssertEqual(route.params.model.id, model.id)
            XCTAssertTrue(route.params.model.abilities.contains(.tool))
            if flashIDs.contains(model.modelId) {
                XCTAssertEqual(model.inputModalities, [.text, .image, .video])
                XCTAssertEqual(TaskModelSlot.options(model, configured), [.low, .high, .max])
                XCTAssertEqual(model.defaultReasoningLevel(provider: configured), .high)
            } else {
                XCTAssertTrue(model.abilities.isEmpty)
                var draft = ProviderModelDraft(model: model)
                draft.toggleAbility(.tool)
                _ = try XCTUnwrap(settings.upsertProviderChatModel(providerId: provider.id.description(),
                    modelUuid: id, modelId: model.modelId, displayName: "Edited", contextWindowTokens: nil,
                    modelType: .chat, manualAbilities: draft.manualAbilities, headers: []))
                XCTAssertFalse(options().contains(model.modelId))
                XCTAssertNil(settings.automationRoute())
                let rejected = try await configure(rt, "models", ["slot":"automation", "model_id":id])
                XCTAssertEqual(rejected["ok"] as? Bool, false)
                let slots = IOSProviderConfigToolService.slotMap(snapshot: settings.snapshot, defaults: settings.defaults)
                XCTAssertEqual(slots["automation"]?["resolved"] as? Bool, false)
            }
        }
    }

    func testIndependentAutomationReasoningWhileFollowingChat() async throws {
        let rt = try runtime()
        let settings = rt.sharedSettings
        let provider = settings.addProvider(IosSettingsMutations.shared.buildOpenAIProvider(
            name: "Chat", apiKey: "fixture", baseUrl: "https://example.invalid/v1",
            modelName: "Custom", modelId: "unlisted-chat"))
        let model = try XCTUnwrap(provider.models.first)
        settings.setCurrentChatModelId(model.id.description())
        settings.setCurrentAssistantChatModelId(model.id.description())
        settings.updateCurrentAssistantReasoningLevel(.medium)
        XCTAssertNil(settings.automationRoute())
        for level in ["high", "off", "low", "follow"] {
            let result = try await configure(rt, "models", ["reasoning": ["automation": level]])
            XCTAssertEqual(result["ok"] as? Bool, true)
            let status = rt.dispatchRuntimeStatusToolCall(pending("runtime_status", [:]).toolCall)
            let runtime = try XCTUnwrap(ChatToolCallParsing.jsonObject(status)?["runtime"] as? [String: Any])
            let automation = try XCTUnwrap(runtime["automation"] as? [String: Any])
            XCTAssertEqual(automation["model_id"] as? String, "")
            XCTAssertEqual(automation["follows_chat"] as? Bool, true)
            XCTAssertEqual(automation["reasoning"] as? String, level)
            XCTAssertEqual(settings.currentAssistantReasoningLevel(), .medium)
            if level == "follow" { XCTAssertNil(settings.automationRoute()) }
            else { XCTAssertEqual(settings.automationRoute()?.params.model.id, model.id) }
        }
    }

    func testAutomationModelEditableAndObservableWithoutChangingChat() async throws {
        let rt = try runtime()
        let settings = rt.sharedSettings
        let provider = settings.addProvider(IosSettingsMutations.shared.buildOpenAIProvider(
            name: "Automation", apiKey: "fixture-secret", baseUrl: "https://example.invalid/v1",
            modelName: "Automation", modelId: "gpt-5.4"))
        let id = try XCTUnwrap(provider.models.first).id.toHexDashString()
        let chat = settings.snapshot.chatModelId
        XCTAssertNil(settings.automationRoute())
        let selected = try await configure(rt, "models", ["slot":"automation", "model_id":id])
        XCTAssertEqual(selected["ok"] as? Bool, true, "\(selected)")
        for level in ["low", "high"] {
            let result = try await configure(rt, "models", ["reasoning":["automation":level]])
            XCTAssertEqual(result["ok"] as? Bool, true, "\(result)")
            let route = try XCTUnwrap(settings.automationRoute())
            XCTAssertEqual(route.provider.id, provider.id)
            XCTAssertEqual(route.params.model.id.toHexDashString(), id)
            XCTAssertEqual(route.params.reasoningLevel, level == "high" ? .high : .low)
        }
        let get = pending("app_config", ["action":"get", "domain":"models"])
        let read = await rt.executeEditable(get, input: get.toolCall.input, confirmed: true)
        let values = try XCTUnwrap(ChatToolCallParsing.jsonObject(read)?["values"] as? [String:Any])
        XCTAssertEqual((values["slots"] as? [String:[String:Any]])?["automation"]?["model_id"] as? String, id)
        XCTAssertEqual((values["reasoning"] as? [String:String])?["automation"], "high")
        let status = rt.dispatchRuntimeStatusToolCall(pending("runtime_status", [:]).toolCall)
        XCTAssertFalse(status.contains("fixture-secret"))
        let info = try XCTUnwrap(ChatToolCallParsing.jsonObject(status)?["runtime"] as? [String:Any])
        let automation = try XCTUnwrap(info["automation"] as? [String:Any])
        XCTAssertEqual(automation["model_id"] as? String, id)
        XCTAssertEqual(automation["reasoning"] as? String, "high")
        let cleared = try await configure(rt, "models", ["slot":"automation", "model_id":""])
        XCTAssertEqual(cleared["ok"] as? Bool, true)
        XCTAssertNil(settings.automationRoute())
        XCTAssertEqual(settings.snapshot.chatModelId, chat)
        XCTAssertEqual(settings.automationStatus["follows_chat"] as? Bool, true)
    }

    func testRejectsInvalidToolLimitUnavailableRuntimeAndReasoning() async throws {
        let rt = try runtime()
        let invalid = try await configure(rt, "settings", ["chatMaxToolResumeCount":12345])
        XCTAssertEqual(invalid["ok"] as? Bool, false)
        if !IOSTerminalBuildPolicy.experimentalRuntimesLinked {
            let terminal = try await configure(rt, "settings", ["terminalExperimentalRuntimesEnabled": true])
            XCTAssertEqual(terminal["ok"] as? Bool, false)
        }
        let provider = rt.sharedSettings.addProvider(IosSettingsMutations.shared.buildOpenAIProvider(
            name: "NoReasoning", apiKey: "fixture", baseUrl: "https://example.invalid/v1",
            modelName: "NoReasoning", modelId: "gpt-4o-mini"))
        let model = try XCTUnwrap(provider.models.first)
        rt.sharedSettings.defaults.set(model.id.description(), forKey: TaskModelSlot.voiceModelKey)
        XCTAssertTrue(TaskModelSlot.options(model, provider).isEmpty)
        let result = try await configure(rt, "models", ["reasoning":["voice":"max"]])
        XCTAssertEqual(result["ok"] as? Bool, false)
        XCTAssertNil(rt.sharedSettings.defaults.string(forKey: TaskModelSlot.voice.key))
    }

    func testCloudConfigUsesInjectedGatewayAndRejectsStaleReads() async throws {
        let rt = try runtime()
        let gateway = MacGatewayStore(defaults: rt.sharedSettings.defaults)
        let connection = MacGatewayConnection(gatewayId:"fixture", name:"cloud", addrs:["example.invalid"],
            port:443, fingerprint:"fp", deviceId:"d")
        func connect(_ status: Int) {
            let client = MacGatewayClient(addrs:["example.invalid"], port:443, fingerprint:"fp", token:"fixture",
                transport: { request, _ in
                    XCTAssertEqual(request.httpMethod, "GET")
                    let body = #"{"gatewayId":"fixture","revision":17,"model":{"provider":"openai","modelId":"a","baseUrl":"https://a.invalid"},"search":{"sources":["bing"],"mode":"fallback"},"credentials":{"modelApiKey":{"configured":true},"exaApiKey":{"configured":false},"braveApiKey":{"configured":false}},"supportedModelProviders":["openai"],"supportedSearchSources":["bing"]}"#
                    return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
                })
            gateway.configureForTesting(connection: connection, client: client)
        }
        connect(200)
        let args = ["domain":"cloud","action":"get"]
        let request = pending("app_config", args)
        let result = try await rt.appConfig("get", args, request, gateway: gateway)
        XCTAssertEqual((result["values"] as? [String:Any])?["revision"] as? Int, 17)
        let cached = try XCTUnwrap(gateway.cloudConfig)
        let write: [String: Any] = ["domain":"cloud", "action":"set", "values":["api_key":"replacement"]]
        for sameGateway in [true, false] {
            var reviewed = cached
            if sameGateway { reviewed.revision -= 1 } else { reviewed.gatewayId = "another" }
            let pending = IOSPendingSSHArguments()
            pending.stage(runId: "r", toolCallId: "c", arguments: IOSWorkspaceStore.json(write),
                          retainForApproval: true, reviewedCloud: reviewed)
            let staged = try XCTUnwrap(pending.takeEntry(runId: "r", toolCallId: "c"))
            XCTAssertEqual(staged.reviewedCloud, reviewed)
            XCTAssertNil(pending.takeEntry(runId: "r", toolCallId: "c"))
            do {
                _ = try await rt.appConfig("set", write, request, gateway: gateway, reviewedCloud: staged.reviewedCloud)
                XCTFail("不能把旧批准用于不同网关或新版本")
            } catch { XCTAssertTrue(error.localizedDescription.contains("重新确认")) }
        }
        gateway.cloudConfigReadIssue = .savedAwaitingRefresh
        XCTAssertThrowsError(try gateway.configurationForTool())
        connect(503)
        gateway.cloudConfig = cached
        do {
            _ = try await rt.appConfig("get", args, request, gateway: gateway)
            XCTFail("刷新失败不能使用旧快照")
        } catch { XCTAssertNotNil(gateway.cloudConfigReadIssue) }
    }
}

extension IOSEditableToolTests {
    func testLongTextDisplayDefaultsValidationAndReadback() async throws {
        let rt = try runtime()
        let args = ["action":"get", "domain":"display"]
        func read() async throws -> [String:Any] {
            let result = try await rt.appConfig("get", args, pending("app_config", args))
            return try XCTUnwrap(result["values"] as? [String:Any])
        }
        let before = try await read()
        XCTAssertEqual(before["pasteLongTextAsFile"] as? Bool, false)
        XCTAssertEqual(before["pasteLongTextThreshold"] as? Int, 1_000)
        for invalid in [0, 99, 150, 10_100] {
            let rejected = try await configure(rt, "display", ["pasteLongTextAsFile":true,"pasteLongTextThreshold":invalid])
            XCTAssertEqual(rejected["ok"] as? Bool, false)
        }
        let badType = try await configure(rt, "display", ["pasteLongTextAsFile":1])
        XCTAssertEqual(badType["ok"] as? Bool, false)
        let unchanged = try await read()
        XCTAssertEqual(unchanged["pasteLongTextAsFile"] as? Bool, false)
        XCTAssertEqual(unchanged["pasteLongTextThreshold"] as? Int, 1_000)
        for count in [100, 10_000] {
            let saved = try await configure(rt, "display", ["pasteLongTextAsFile":true,"pasteLongTextThreshold":count])
            XCTAssertEqual(saved["ok"] as? Bool, true)
            let after = try await read()
            XCTAssertEqual(after["pasteLongTextAsFile"] as? Bool, true)
            XCTAssertEqual(after["pasteLongTextThreshold"] as? Int, count)
            IOSChatRenderPreferences.shared.syncFromDefaults(rt.sharedSettings.defaults)
            XCTAssertTrue(IOSChatRenderPreferences.shared.pasteLongTextAsFile)
            XCTAssertEqual(IOSChatRenderPreferences.shared.pasteLongTextThreshold, count)
            IOSChatRenderPreferences.shared.syncFromDefaults()
        }
    }
}
