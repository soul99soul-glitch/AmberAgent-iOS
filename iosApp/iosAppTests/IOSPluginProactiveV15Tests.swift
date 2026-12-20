import XCTest
@preconcurrency import Shared
@testable import iosApp

@MainActor
final class IOSPluginProactiveV15Tests: IOSRecipeIntegrationTestCase {
    private func diary() throws -> [String: Data] {
        let files = try XCTUnwrap(IOSPluginDevelopmentSDK.diaryExample()["files"] as? [String: Any])
        return try files.mapValues { value in
            try (value as? String).map { Data($0.utf8) } ?? JSONSerialization.data(withJSONObject: value)
        }
    }

    func testMissedIntervalsCoalesceOrSkipAndOverridePersists() async throws {
        let root = tempRoot()
        let plugins = IOSPluginFileStore(baseDirectory: root)
        let files = [
            "plugin.json": try jsonData([
                "id": "watcher", "name": "watch",
                "triggers": [
                    ["id": "pulse", "kind": "interval", "intervalMinutes": 5, "entry": "pulse.js"] as [String: Any],
                    ["id": "skip", "kind": "interval", "intervalMinutes": 5, "entry": "pulse.js", "missedPolicy": "skip"] as [String: Any]
                ]
            ]),
            "pulse.js": Data("storage.set(context.triggerId,context); storage.set('runs',(storage.get('runs')||0)+1);".utf8)
        ]
        try plugins.applyPlugin(files: files)
        let due = try XCTUnwrap(plugins.eventStates().first?.nextRunAtMs)
        let now = Date(timeIntervalSince1970: Double(due) / 1000 + 630)
        let scheduler = IOSWakeScheduler(store: IOSWakeTaskStore(fileURL: root.appendingPathComponent("wake.json")),
                                        now: { now }, pluginStore: plugins)
        let success = await scheduler.performBackgroundWake()
        XCTAssertTrue(success)
        await scheduler.applicationBecameActive()
        let kv = IOSPluginKVStore(baseDirectory: root, pluginId: "watcher")
        XCTAssertEqual(kv.get(key: "runs"), "1")
        XCTAssertNil(kv.get(key: "skip"))
        let context = try XCTUnwrap(parse(kv.get(key: "pulse") ?? ""))
        XCTAssertEqual(context["scheduledForMs"] as? Int64, due)
        XCTAssertEqual(context["missedCount"] as? Int, 3)
        let skipped = try XCTUnwrap(plugins.eventStates().first { $0.id == "skip" })
        XCTAssertEqual(skipped.nextRunAtMs, due + 900_000)
        let jittered = Date(timeIntervalSince1970: Double(due + 900_000) / 1000 + 2)
        let executed = try await IOSPluginEventRunner.run(skipped, store: plugins, now: jittered) { _, _ in XCTFail() }
        XCTAssertEqual(try parse(kv.get(key: "skip") ?? "{}")?["scheduledForMs"] as? Int64, due + 900_000)
        _ = try executed.change("update", args: ["missed_policy": "coalesce"], store: plugins)
        XCTAssertEqual(try plugins.eventStates().first { $0.id == "skip" }?.missedPolicy, "coalesce")
        let cron = try XCTUnwrap(IOSPluginCron("*/5 * * * *"))
        let start = try XCTUnwrap(cron.next(after: now))
        XCTAssertEqual(cron.count(from: start, through: start.addingTimeInterval(630)), 3)
    }

    func testValidationAndDryRunOnlyPreviewSubagent() async throws {
        let plugins = IOSPluginFileStore(baseDirectory: tempRoot())
        var files = try diary()
        var manifest = try XCTUnwrap(try JSONSerialization.jsonObject(with: files["plugin.json"]!) as? [String: Any])
        var trigger = try XCTUnwrap((manifest["triggers"] as? [[String: Any]])?.first)
        for (key, value) in [("missedPolicy", "all" as Any), ("subagent", ["instructions": "x", "maxTurns": 11] as Any)] {
            var invalid = trigger
            invalid[key] = value
            manifest["triggers"] = [invalid]
            files["plugin.json"] = try jsonData(manifest)
            XCTAssertThrowsError(try plugins.validateCandidate(files: files)) { XCTAssertTrue($0.localizedDescription.contains(key)) }
        }
        trigger["subagent"] = ["instructions": "write"]
        manifest["triggers"] = [trigger]
        manifest["capabilities"] = ["historyRead": "yes"]
        files["plugin.json"] = try jsonData(manifest)
        XCTAssertThrowsError(try plugins.validateCandidate(files: files)) { XCTAssertTrue($0.localizedDescription.contains("historyRead")) }
        XCTAssertThrowsError(try IOSPluginWake(["wake": true, "mode": "subagent", "subagent": ["instructions": "test", "maxTurns": 11]]))
        XCTAssertThrowsError(try IOSPluginWake(["wake": true, "mode": "subagent", "subagent": ["instructions": "test", "allowedTools": ["spawn_agent"]]]))
        manifest["capabilities"] = [:] as [String: Bool]
        files["plugin.json"] = try jsonData(manifest)
        files["triggers/check.js"] = Data("return {wake:true,mode:'subagent'};".utf8)
        let package = try plugins.validateCandidate(files: files)
        let service = IOSPluginToolService(workspaceStore: makeWorkspaceStore(root: tempRoot()), pluginStore: plugins, refreshRegistry: { nil })
        let result = try await service.testEvent(["trigger_id":"daily"], package: package)
        let decision = try XCTUnwrap(try parse(result)?["wakeDecision"] as? [String: Any])
        let preview = try XCTUnwrap(decision["subagent"] as? [String: Any])
        XCTAssertEqual(preview["allowedTools"] as? [String], ["plugin_self"])
        XCTAssertEqual(preview["maxTurns"] as? Int, 6)
        XCTAssertTrue(try plugins.eventStates().isEmpty)
    }

    func testHistoryReadsPersistedOriginalsVoiceAndArchiveWithStablePaginationAndDeletion() async throws {
        let root = tempRoot()
        let store = IOSConversationStore(baseDirectory: root)
        await store.bootstrap()
        let id = try XCTUnwrap(store.currentConversation?.id)
        let key = id.toHexDashString()
        let first = userMessage("原文 token=secretXYZ 验证码：123456")
        let assistant = assistantText("答复")
        let voice = makeMessage(role: .user, parts: [IosToolOutputJsonBridge.shared.textPart(
            text: "语音记录", metadata: ChatVoiceCallMetadata.makeTranscriptMetadata(callId: "voice")
        )])
        let compacted = userMessage("覆盖区原文")
        let instant = KotlinInstant.companion.fromEpochMilliseconds(epochMilliseconds: 0)
        let reasoning = makeAssistantMessage(parts: [UIMessagePart.Reasoning(
            reasoning: "never-reasoning", createdAt: instant, finishedAt: nil, metadata: nil
        )])
        let messages = [first, assistant, voice, compacted, reasoning, UIMessage.companion.system(prompt: "never-system"),
                        toolCallMessage(toolCallId: "secret", toolName: "fake", input: "never-args")]
        await store.saveCurrent(messages: messages)
        let compaction = IOSContextCompactionCoordinator.shared
        defer { try? compaction.removeCompacts(conversationIds: [key]) }
        try compaction.insertTestCompact(IOSConversationCompact(
            id: "history-compact", conversationId: key, summary: "never-summary", level: 1,
            sourceStartIndex: 3, sourceEndIndex: 3, sourceMessageIds: [compacted.id.toHexDashString()],
            tokenEstimate: 1, createdAt: 1, updatedAt: 1, status: "completed"
        ))
        let episodes = ChatEpisodeStore(storage: store.storage, baseDirectoryURL: root)
        let episode = try XCTUnwrap(episodes.sealCurrentEpisodeIfNeeded(conversationId: key, messages: [first, assistant], reason: .manualNewTopic))
        await episodes.flushPendingWritesForTesting()
        let plugins = IOSPluginFileStore(baseDirectory: root)
        let files = try diary()
        let package = try plugins.validateCandidate(files: files)
        func reader() -> IOSPluginHistory? {
            IOSPluginHistory(store: store, directory: root, pluginId: "daily_notes", hash: package.hash, capabilities: package.manifest.capabilities)
        }
        XCTAssertNil(reader())
        try plugins.applyPlugin(files: files)
        let history = try XCTUnwrap(reader())
        func read(_ op: String, _ args: [String: Any] = [:]) async throws -> [String: Any] {
            let output = await history.call(op, arguments: IOSWorkspaceStore.json(args))
            XCTAssertFalse(output.contains("never-") || output.contains("secretXYZ") || output.contains("123456"), output)
            return try XCTUnwrap(parse(output))
        }
        let days = try await read("list_days")
        XCTAssertFalse((days["days"] as? [[String: Any]] ?? []).isEmpty)
        let search = try await read("search", ["query":"原文 token"])
        let row = try XCTUnwrap((search["records"] as? [[String: Any]])?.first)
        XCTAssertEqual(row["archived"] as? Bool, true)
        XCTAssertEqual(row["episodeId"] as? String, episode.id)
        let all = try await read("read_range", ["fromMs": 0, "toMs": 4_000_000_000_000 as Int64])
        let records = try XCTUnwrap(all["records"] as? [[String: Any]])
        XCTAssertEqual(records.count, 4)
        XCTAssertEqual(records.first { $0["text"] as? String == "覆盖区原文" }?["archived"] as? Bool, true)
        XCTAssertTrue(records.contains { $0["role"] as? String == "voice_transcript" })
        let firstPage = try await read("delta", ["limit":1])
        XCTAssertEqual(firstPage["truncated"] as? Bool, true)
        let next = try await read("delta", ["cursor":try XCTUnwrap(firstPage["nextCursor"] as? String)])
        XCTAssertEqual((next["records"] as? [[String: Any]])?.count, 3)
        let filtered = try await read("delta", ["includeArchived": false, "includeVoiceTranscripts": false])
        XCTAssertEqual((filtered["records"] as? [[String: Any]])?.count, 0)
        let excluded = try await read("delta", ["excludeConversationIds":[key]])
        XCTAssertEqual((excluded["records"] as? [[String: Any]])?.count, 0)
        let service = IOSPluginToolService(workspaceStore: makeWorkspaceStore(root: root), pluginStore: plugins, refreshRegistry: { nil }, historyStore: { store })
        let preview = try await service.testEvent(["trigger_id":"daily"], package: package)
        XCTAssertEqual((try parse(preview)?["wakeDecision"] as? [String: Any])?["mode"] as? String, "subagent", preview)
        let deleted = await store.deleteConversation(id: id)
        XCTAssertTrue(deleted)
        let afterDelete = try await read("delta")
        XCTAssertEqual((afterDelete["records"] as? [[String: Any]])?.count, 0)
        try plugins.setPluginEnabled(id: "daily_notes", enabled: false)
        let denied = try await read("delta")
        XCTAssertEqual(denied["ok"] as? Bool, false)
    }

    func testHistoryGrantIsBoundToApprovedCandidateAndRecheckedOnReplacement() async throws {
        let root = tempRoot()
        let workspace = makeWorkspaceStore(root: root)
        let runtime = makeRuntime(root: root, ledger: IOSRunEventLogLedger(log: IOSRunEventLog()), workspaceStore: workspace)
        let files = try diary()
        let directory = "/workspace/diary"
        for (path, data) in files {
            try await seedWorkspaceRecipe(workspace: workspace, json: data, workspacePath: "\(directory)/\(path)")
        }
        let preview = try runtime.pluginToolService.preparePluginImport(arguments: #"{"workspace_directory":"/workspace/diary"}"#)
        XCTAssertTrue(preview.preview.capabilityScopes.contains { $0.contains("只读对话历史") })
        let call = makeRecipeToolCall(name: "plugin_test", input: #"{"workspace_directory":"/workspace/diary","trigger_id":"daily"}"#)
        let approval = await executeRecipeCall(runtime: runtime, toolCall: call, snapshot: nil, bridge: nil, runId: UUID().uuidString)
        guard case .waitingForApproval(.mcp(let request)) = approval else { return XCTFail("历史读取未审批") }
        XCTAssertTrue(request.reason.contains("对话历史"))
        let store = runtime.pluginToolService.pluginStore
        let receipt = try store.applyPlugin(files: files)
        XCTAssertTrue(store.hasHistoryGrant(id: receipt.id, hash: receipt.hash))
        var replaced = files
        replaced["triggers/check.js"] = Data("return false;".utf8)
        try store.applyPlugin(files: replaced)
        XCTAssertFalse(store.hasHistoryGrant(id: receipt.id, hash: receipt.hash))
    }

    func testLowFrequencyHooksWhitelistMetadataAndPreventRecursiveWake() async throws {
        let root = tempRoot()
        let plugins = IOSPluginFileStore(baseDirectory: root)
        let files = [
            "plugin.json": try jsonData(["id":"hooks", "name":"Hooks", "hooks":[
                ["id":"episode","event":"conversation.archived","entry":"event.js"],
                ["id":"call","event":"voice_call.ended","entry":"event.js"],
                ["id":"turn","event":"after_turn","entry":"event.js"]
            ]]),
            "event.js": Data("storage.set(context.hookEvent,context); return {wake:true, mode:'subagent',subagent:{instructions:'work'}};".utf8)
        ]
        try plugins.applyPlugin(files: files)
        let kv = IOSPluginKVStore(baseDirectory: root, pluginId: "hooks")
        for item in try plugins.eventStates() {
            let updated = try await IOSPluginEventRunner.run(item, store: plugins, now: Date(), scheduled: true,
                metadata: ["conversationId":"cid","episodeId":"ep","messageCount":3,"callId":"call","turnCount":2,
                           "durationSec":20, "text":"never-body"]) { _, _ in
                XCTAssertNotEqual(item.event, "after_turn")
            }
            if item.event == "after_turn" { XCTAssertEqual(updated.reason, "suppressed_recursion") }
            let raw = try XCTUnwrap(kv.get(key: item.event!))
            XCTAssertFalse(raw.contains("never-body"))
            let context = try XCTUnwrap(parse(raw))
            XCTAssertEqual(context["callId"] as? String, item.id == "call" ? "call" : nil)
            XCTAssertEqual(context["episodeId"] as? String, item.id == "episode" ? "ep" : nil)
        }
    }

    func testWorkerUsesOnlySelfAndHistoryAndNeverWritesToConversation() async throws {
        let root = tempRoot()
        let store = IOSConversationStore(baseDirectory: root)
        await store.bootstrap()
        let id = try XCTUnwrap(store.currentConversation?.id)
        await store.saveCurrent(messages: [userMessage("仅作素材")])
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "worker-\(UUID().uuidString)"))
        let settings = IOSSharedSettingsStore(userDefaults: defaults)
        let runtime = ChatToolRuntime(
            settingsStore: SettingsStore(userDefaults: defaults), sharedSettings: settings, localToolExecutor: nil,
            searchTransport: RecipeNoopSearchTransport(), mcpManager: IOSMcpManager(sharedSettings: settings, configStore: .shared),
            workspaceStore: makeWorkspaceStore(root: root), conversationStoreProvider: { store }, recipeStoreBaseDirectory: root
        )
        let plugins = runtime.pluginToolService.pluginStore
        try plugins.applyPlugin(files: diary())
        let tick = try XCTUnwrap(plugins.eventStates().first)
        let wake = try XCTUnwrap(IOSPluginWake(["wake":true, "mode":"subagent", "subagent":["instructions":"write"]]))
        let worker = try XCTUnwrap(wake.subagent)
        let provider = IOSAgentToolEngineTestCase.ParamsRecordingProvider([
            toolCallMessage(toolCallId: "a", toolName: "history_delta", input: "{}"),
            toolCallMessage(toolCallId: "b", toolName: "plugin__daily_notes__save", input: #"{"note":"记录","cursor":"page1"}"#),
            assistantText("完成")
        ])
        try await worker.run(wake: wake, state: tick, plugins: plugins, runtime: runtime,
                             providerSetting: makeProviderSetting(), params: makeParams(tools: IOSWakeToolCatalog.declarations),
                             provider: provider)
        let tools = try XCTUnwrap(provider.recordedParams.first?.tools)
        XCTAssertEqual(Set(tools.map(\.name)), ["history_list_days","history_read_range","history_delta","history_search","plugin__daily_notes__save"])
        XCTAssertEqual(provider.recordedParams.count, 3)
        let historyResult = try XCTUnwrap(toolOutputText(in: provider.recordedMessages.last ?? [], toolCallId: "a"))
        XCTAssertTrue(historyResult.contains("仅作素材"), historyResult)
        let saveResult = try XCTUnwrap(toolOutputText(in: provider.recordedMessages.last ?? [], toolCallId: "b"))
        XCTAssertEqual(try parse(saveResult)?["ok"] as? Bool, true, saveResult)
        XCTAssertTrue(provider.recordedMessages.first?.first?.toText().contains("仅作素材") == true)
        let kv = IOSPluginKVStore(baseDirectory: root, pluginId: "daily_notes")
        XCTAssertEqual(kv.get(key: "cursor"), #""page1""#)
        let live = try await store.messagesForExport(for: id)
        XCTAssertEqual(live?.count, 1)
        let limited = IOSPluginSubagent(role: nil, instructions: "work", allowedTools: [], maxTurns: 1)
        let nested = IOSAgentToolEngineTestCase.ParamsRecordingProvider([
            toolCallMessage(toolCallId: "nested", toolName: "spawn_agent", input: "{}")
        ])
        do {
            try await limited.run(wake: wake, state: tick, plugins: plugins, runtime: runtime,
                                  providerSetting: makeProviderSetting(), params: makeParams(tools: []), provider: nested)
        } catch { XCTAssertEqual(error.localizedDescription, "subagent_turn_limit") }
        XCTAssertTrue(nested.recordedParams.first?.tools.isEmpty == true)
        XCTAssertEqual(nested.recordedParams.count, 1)
        let repeatSearch = IOSAgentToolEngineTestCase.ParamsRecordingProvider((1...5).map {
            toolCallMessage(toolCallId: "search-\($0)", toolName: "history_search", input: #"{"query":"no-match"}"#)
        })
        let budget = IOSPluginSubagent(role: nil, instructions: "query", allowedTools: ["history_read"], maxTurns: 5)
        do {
            try await budget.run(wake: wake, state: tick, plugins: plugins, runtime: runtime,
                                 providerSetting: makeProviderSetting(), params: makeParams(tools: []), provider: repeatSearch)
            XCTFail("Repeated calls must stop without an extra summary request.")
        } catch {
            XCTAssertTrue(["subagent_failed", "subagent_turn_limit"].contains(error.localizedDescription))
        }
        XCTAssertEqual(repeatSearch.recordedParams.count, 5)
        XCTAssertFalse(repeatSearch.recordedParams[0].tools.contains { $0.name.hasPrefix("plugin__") })
    }
}
