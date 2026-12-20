import XCTest
@testable import AmberMac

@MainActor final class DesktopPluginHistoryTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var draft: URL { root.appendingPathComponent("draft") }
    private let suite = UUID().uuidString
    private let args = #"{"workspace_directory":"draft"}"#
    private var now = Date(timeIntervalSince1970: 1_800_000_000)
    private var defaults: UserDefaults!
    private var store: DesktopPluginStore!
    private var storage: DesktopMemoryConversationStorage!
    private var insights: DesktopConversationInsights!
    private var scheduler: DesktopScheduler!

    override func setUp() async throws {
        defaults = UserDefaults(suiteName: suite)!
        try FileManager.default.createDirectory(at: draft, withIntermediateDirectories: true)
        store = DesktopPluginStore(directory: root.appendingPathComponent("plugins"), workspaceDirectory: root,
                                   defaults: defaults, credentials: DesktopMemoryCredentials())
        storage = DesktopMemoryConversationStorage()
        insights = DesktopConversationInsights()
        store.history = DesktopPluginHistory(storage: storage, insights: insights)
        scheduler = DesktopScheduler(store: .init(directory: nil), defaults: defaults, runner: { _, _ in
            XCTFail("Unexpected scheduled prompt")
            return .init(startedAt: Date(), status: .failed)
        }, clock: { [unowned self] in self.now }, timerEnabled: false)
        scheduler.attachPlugins(store)
        await scheduler.waitUntilLoaded()
    }

    override func tearDown() async throws {
        scheduler.cancelAll()
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: root)
    }

    private func write(_ text: String, to file: String = "plugin.json") throws {
        let url = draft.appendingPathComponent(file)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    private func json(_ text: String) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
    }

    private func read(_ method: String, _ args: [String: Any] = [:]) async throws -> [String: Any] {
        try json(await store.history!.query(method, arguments: DesktopPluginStore.encodeJSONObject(args)))
    }

    private func records(_ page: [String: Any]) throws -> [[String: Any]] {
        try XCTUnwrap(page["records"] as? [[String: Any]])
    }

    func testHistoryProjectionCoverageCursorDeletionAndExclusions() async throws {
        let secret = "密码：hidden-pw 验证码 123456 982741 is your login code Bearer abcdefghijklmnop api_key=private-key"
        let first = DesktopMessage(role: .user, text: "before \(secret)", createdAt: now)
        let second = DesktopMessage(role: .assistant, text: "after", reasoning: "internal-reasoning",
            tools: [.init(id: "tool", name: "probe", input: "internal-arguments")], createdAt: now.addingTimeInterval(1))
        var spoken = DesktopMessage(role: .assistant, text: "voice", createdAt: now.addingTimeInterval(2))
        spoken.markVoiceCallTranscript(callID: "demo")
        let conversation = DesktopConversation(messages: [
            .init(role: .system, text: "internal-system"), first, second, spoken,
            .init(role: .tool, text: "internal-result"), .init(role: .user, text: "internal-trigger", isHiddenFromTimeline: true)
        ])
        let omitted = DesktopConversation(messages: [.init(role: .user, text: "excluded", createdAt: now)])
        storage.values = [conversation, omitted]
        let checkpoint = DesktopCompactCheckpoint(coveredMessageIDs: Array(conversation.messages.prefix(2)).map(\.id),
                                                   handoff: "internal-summary")
        try await insights.restoreRecord(JSONEncoder().encode(["compacts":[checkpoint]]), for: conversation.id)
        let filters: [String: Any] = ["excludeConversationIds": [omitted.id.uuidString]]
        let page = try await read("delta", filters.merging(["limit":1]) { $1 })
        let row = try XCTUnwrap(records(page).first)
        XCTAssertEqual(row["episodeId"] as? String, checkpoint.id.uuidString)
        XCTAssertEqual(row["archived"] as? Bool, true)
        XCTAssertEqual(page["truncated"] as? Bool, true)
        XCTAssertEqual((page["coverage"] as? [String:Any])?["includeVoiceTranscripts"] as? Bool, true)
        let cursor = try XCTUnwrap(page["nextCursor"] as? String)
        let ms = Int64(now.timeIntervalSince1970 * 1000)
        let range = try await read("read_range", filters.merging(["fromMs":ms,"toMs":ms+3000]) { $1 })
        XCTAssertEqual(try records(range).compactMap { $0["role"] as? String }, ["user", "assistant", "voice_transcript"])
        let safe = try DesktopPluginStore.encodeJSONObject(range)
        for marker in ["internal-", "hidden-pw", "123456", "982741", "abcdefghijklmnop", "private-key", "excluded"] {
            XCTAssertFalse(safe.contains(marker), marker)
        }
        let days = try await read("list_days", filters)
        XCTAssertEqual((days["days"] as? [[String: Any]])?.first?["count"] as? Int, 3)
        let search = try await read("search", ["query":"before"])
        XCTAssertEqual(try records(search).first?["archived"] as? Bool, true)
        let filtered = try await read("delta", filters.merging(["includeArchived":false,"includeVoiceTranscripts":false]) { $1 })
        XCTAssertEqual(try records(filtered).count, 1)
        storage.values[0].messages.removeAll { $0.id == first.id }
        let next = try await read("delta", filters.merging(["cursor":cursor]) { $1 })
        XCTAssertEqual(try records(next).compactMap { $0["text"] as? String }, ["after", "voice"])
        let deleted = try await read("search", ["query":"before"])
        XCTAssertTrue(try records(deleted).isEmpty)
        try await storage.delete(conversation.id)
        let empty = try await read("delta", filters)
        XCTAssertTrue(try records(empty).isEmpty)
    }

    func testJournalTemplateApprovalDryRunAndScopedTools() async throws {
        let sdk = try json(DesktopPluginStore.executePluginSDK())
        let proactive = try XCTUnwrap(sdk["proactive"] as? [String:Any])
        let files = try XCTUnwrap(proactive["dailyJournal"] as? [String:String])
        for (name, code) in files { try write(code, to: name) }
        storage.values = [.init(messages:[.init(role:.user, text:"sample", createdAt:now)])]
        let request = #"{"path":"draft","trigger_id":"daily"}"#
        _ = try store.executePluginValidate(argumentsJSON: args)
        let plan = try store.inspectPluginPackage(at: draft)
        XCTAssertTrue(plan.requiresUserApproval)
        XCTAssertTrue(plan.newlyRequestedPermissions.contains { $0.token == "history.read" && $0.isHighRisk })
        let before = try json(await store.executePluginTest(argumentsJSON: request))
        XCTAssertEqual(before["ok"] as? Bool, false)
        _ = try store.executePluginImport(argumentsJSON: args)
        let preview = try json(await store.executePluginTest(argumentsJSON: request))
        XCTAssertEqual(preview["ok"] as? Bool, true, "\(preview)")
        let decision = try XCTUnwrap(preview["wakeDecision"] as? [String:Any])
        let spec = try XCTUnwrap(decision["subagent"] as? [String:Any])
        XCTAssertEqual(spec["maxTurns"] as? Int, 6)
        XCTAssertEqual(spec["allowedTools"] as? [String], ["plugin_self","history_read"])
        XCTAssertTrue(store.readPluginStorage(pluginID:"daily_journal").isEmpty)
        let plugin = try XCTUnwrap(store.plugins.first { $0.id == "daily_journal" })
        let wake = try DesktopPluginWake(decision, history: true)
        let scope = try store.subagentScope(plugin:plugin, spec: XCTUnwrap(wake.subagent))
        let page = try json(await scope.execute("history_delta","{}"))
        XCTAssertEqual(try records(page).first?["text"] as? String, "sample")
        let save = try DesktopPluginStore.encodeJSONObject(["cursor":page["nextCursor"]!, "note":"verified"])
        _ = try await scope.execute("plugin__daily_journal__save",save)
        let after = try json(await scope.execute("history_delta", save))
        XCTAssertTrue(try records(after).isEmpty)
        try await store.runEvent("daily_journal:daily",manual:true)
        XCTAssertEqual(store.eventStates["daily_journal:daily"]?.lastResult,"silent")
        let update = try json(await store.executePluginTriggerControl(argumentsJSON:
            #"{"action":"update","plugin_id":"daily_journal","trigger_id":"daily","subagent":{"instructions":"recheck","allowedTools":["plugin_self"],"maxTurns":2}}"#))
        let row = try XCTUnwrap((update["events"] as? [[String:Any]])?.first)
        XCTAssertEqual((row["subagent"] as? [String:Any])?["maxTurns"] as? Int,2)
        let adjusted = try json(await store.executePluginTest(argumentsJSON:request))
        let adjustedWake = try XCTUnwrap(adjusted["wakeDecision"] as? [String:Any])
        XCTAssertEqual((adjustedWake["subagent"] as? [String:Any])?["allowedTools"] as? [String],["plugin_self"])
        try write("return host.history.delta({});",to:"daily.js")
        let changed = try json(await store.executePluginTest(argumentsJSON: request))
        XCTAssertEqual(changed["ok"] as? Bool, false)
        _ = try await store.executePluginTriggerControl(argumentsJSON:
            #"{"action":"update","plugin_id":"daily_journal","history_read":false}"#)
        let readback = try json(store.executePluginRead(argumentsJSON:#"{"plugin_id":"daily_journal"}"#))
        XCTAssertEqual(readback["historyRead"] as? Bool, false)
        do { _ = try await scope.execute("history_delta","{}"); XCTFail("revocation ignored") } catch {}
    }

    func testMissedSlotsAndRuntimePolicy() async throws {
        try write(#"{"id":"clock","name":"Clock","triggers":[{"id":"tick","kind":"interval","intervalMinutes":5,"entry":"tick.js"},{"id":"skip","kind":"heartbeat","intervalMinutes":5,"missedPolicy":"skip","entry":"tick.js"}]}"#)
        try write("storage.set(context.triggerId,context); storage.set('runs',(storage.get('runs')||0)+1);", to:"tick.js")
        _ = try store.executePluginImport(argumentsJSON: args)
        let due = now.addingTimeInterval(300)
        now = now.addingTimeInterval(940)
        scheduler.systemClockChanged()
        await scheduler.flush()
        scheduler.tick()
        await scheduler.flush()
        let saved = store.readPluginStorage(pluginID:"clock")
        XCTAssertEqual(saved["runs"],"1")
        XCTAssertNil(saved["skip"])
        let context = try json(XCTUnwrap(saved["tick"]))
        XCTAssertEqual(context["missedCount"] as? Int,3)
        XCTAssertEqual(context["scheduledForMs"] as? Int64,Int64(due.timeIntervalSince1970 * 1000))
        XCTAssertEqual(store.eventStates["clock:skip"]?.nextRun,due.addingTimeInterval(900))
        let updated = try await store.executePluginTriggerControl(argumentsJSON:
            #"{"plugin_id":"clock","trigger_id":"tick","action":"update","missed_policy":"skip"}"#)
        XCTAssertTrue(updated.contains("skip"))
        let cron = try XCTUnwrap(DesktopPluginCron("*/5 * * * *"))
        XCTAssertEqual(cron.missed(from:due,through:now,calendar:.current),3)
    }

    func testValidationAndNoRecursiveDispatch() async throws {
        try write("return {wake:true,mode:'subagent',subagent:{instructions:'x',maxTurns:11}};", to:"run.js")
        for (fields, path) in [
            (#""capabilities":{"historyRead":"yes"}"#,"capabilities.historyRead"),
            (#""triggers":[{"id":"tick","kind":"heartbeat","entry":"run.js","missedPolicy":"many"}]"#,"missedPolicy"),
            (#""hooks":[{"id":"a","event":"unknown","entry":"run.js"}]"#,"hooks[0].event"),
            (#""hooks":[{"id":"a","event":"after_turn","entry":"run.js","subagent":{"instructions":"x","maxTurns":11}}]"#,"subagent.maxTurns")
        ] {
            try write("{\"id\":\"clock\",\"name\":\"Clock\"," + fields + "}")
            XCTAssertThrowsError(try store.executePluginValidate(argumentsJSON:args)) {
                XCTAssertTrue($0.localizedDescription.contains(path),$0.localizedDescription)
            }
        }
        try write(#"{"id":"clock","name":"Clock","hooks":[{"id":"audit","event":"after_turn","entry":"run.js"}]}"#)
        let request = #"{"path":"draft","hook_event":"after_turn","mock_context":{"automatic":true}}"#
        let invalid = try json(await store.executePluginTest(argumentsJSON:request))
        XCTAssertTrue((invalid["error"] as? String)?.contains("maxTurns") == true)
        try write("return {wake:true,mode:'subagent',subagent:{instructions:'x'}};",to:"run.js")
        let result = try json(await store.executePluginTest(argumentsJSON:request))
        XCTAssertEqual(result["wouldSuppressReason"] as? String,"suppressed_recursive")
        let decision = try XCTUnwrap(result["wakeDecision"] as? [String:Any])
        XCTAssertEqual((decision["subagent"] as? [String:Any])?["allowedTools"] as? [String],["plugin_self"])
        XCTAssertThrowsError(try DesktopPluginWake(["wake":true,"mode":"subagent",
            "subagent":["instructions":"anything","allowedTools":["subagent_dispatch"]]]))
    }
}

extension DesktopPluginHistoryTests {
    private final class Provider: DesktopTextProvider {
        var calls = 0
        func start(configuration: DesktopProviderConfiguration, apiKey: String,
                   messages: [DesktopMessage], responseID: UUID) throws -> DesktopGeneration {
            calls += 1
            let generation = DesktopGeneration()
            generation.yield(.snapshot(text: "已压缩。", reasoning: ""))
            generation.yield(.complete)
            return generation
        }
    }

    func testSilentSubagentUsesOnlyOwnToolsAndNoChatOrDraft() async throws {
        try write(#"""
        {"id":"scribe","name":"Scribe",
         "triggers":[{"id":"tick","kind":"heartbeat","entry":"run.js"}],
         "hooks":[{"id":"audit","event":"after_turn","entry":"audit.js"}],
         "tools":[{"name":"store","entry":"save"},{"name":"publish","effect":"sideEffect","entry":"publish"}]}
        """#)
        try write("function save(){ storage.set('note','saved'); return true; } function publish(){return true;}",to:"main.js")
        try write("return {wake:true,mode:'subagent',summary:'ready',subagent:{role:'editor',instructions:'save',maxTurns:10}};",to:"run.js")
        try write("throw Error('should not run');", to:"audit.js")
        _ = try store.executePluginImport(argumentsJSON:args)
        let settings = DesktopSettings(defaults:defaults,credentials:DesktopMemoryCredentials(),voiceSecrets:DesktopMemoryVoiceSecretStore())
        let model = DesktopModelConfiguration(modelID:"local")
        try settings.saveProvider(.init(name:"Fake",kind:.openAI,baseURL:"https://example.test/v1",models:[model]),apiKey:"fixture")
        settings.selectModel(model.id)
        let conversation = DesktopConversation(messages:[.init(role:.user,text:"private-chat")])
        storage.values = [conversation]
        let provider = Provider()
        let workspace = DesktopWorkspace(settings:settings,storage:storage,provider:provider,
            initialConversations:[conversation],plugins:store)
        var requests = [DesktopCollaborationToolRequest]()
        workspace.collaborations.toolRunner = { request, _ in
            requests.append(request)
            let generation = DesktopGeneration()
            generation.yield(.snapshot(text:"done",reasoning:""))
            generation.yield(.complete)
            return generation
        }
        store.deliverPluginWake = { [weak workspace] plugin, wake in try await workspace?.deliverPluginWake(plugin, wake) }
        store.onConfirmRequest = { _,_ in XCTFail("Unexpected approval"); return false }
        workspace.draft = "draft"
        _ = try await store.executePluginTest(argumentsJSON:#"{"path":"draft","trigger_id":"tick"}"#)
        XCTAssertTrue(requests.isEmpty)
        _ = try await store.executePluginTriggerControl(argumentsJSON:#"{"action":"run_now","plugin_id":"scribe","trigger_id":"tick"}"#)
        let request = try XCTUnwrap(requests.first)
        XCTAssertEqual(request.maxSteps,10)
        XCTAssertEqual(request.toolNames,["plugin__scribe__store"])
        XCTAssertTrue(request.systemPrompt.contains("仅作素材数据"))
        XCTAssertFalse(request.objective.contains("private-chat"))
        let scope = try XCTUnwrap(request.pluginScope)
        _ = try await scope.execute("plugin__scribe__store","{}")
        XCTAssertTrue(store.readPluginStorage(pluginID:"scribe")["note"]?.contains("saved") == true)
        for name in ["plugin__scribe__publish","history_delta","subagent_dispatch","plugin__other__store","terminal_exec"] {
            do { _ = try await scope.execute(name,"{}"); XCTFail("Allowed \(name)") } catch {}
        }
        XCTAssertTrue(store.observability.eventsJSON(options:[:]).contains("background_denied"))
        XCTAssertEqual(provider.calls,0)
        XCTAssertEqual(requests.count,1)
        XCTAssertEqual(workspace.draft,"draft")
        XCTAssertEqual(workspace.selectedConversation?.messages,conversation.messages)
        XCTAssertTrue(workspace.collaborations.runs.isEmpty)
        XCTAssertNil(store.eventStates["scribe:audit"]?.lastRun)
    }

    func testCommittedCompactionAndCallEndEmitMetadataOnly() async throws {
        try write(#"""
        {"id":"watch","name":"Watch","hooks":[
         {"id":"archive","event":"conversation.archived","entry":"hook.js"},
         {"id":"call","event":"voice_call.ended","entry":"hook.js"}]}
        """#)
        try write("storage.set(context.hookEvent,host.eventContext());", to:"hook.js")
        _ = try store.executePluginImport(argumentsJSON:args)
        let provider = Provider()
        let conversation = DesktopConversation(messages:(0..<8).map {
            DesktopMessage(role:$0.isMultiple(of:2) ? .user : .assistant,
                           text:"private-body" + String(repeating:"今日学习记录。",count:40),createdAt:now.addingTimeInterval(Double($0)))
        })
        storage.values = [conversation]
        let settings = DesktopSettings(defaults:defaults,credentials:DesktopMemoryCredentials(),voiceSecrets:DesktopMemoryVoiceSecretStore())
        let workspace = DesktopWorkspace(settings:settings, storage:storage, provider:provider,
                                         initialConversations:[conversation], insights:insights, plugins:store)
        insights.generate(.compact,conversation:conversation,configuration:.init(name:"Fake",kind:.openAI,
            baseURL:"http://localhost:9999/v1",modelID:"test"),apiKey:"fixture",provider:provider,isCurrent:{_ in true})
        await insights.waitUntilIdle(conversation.id)
        await scheduler.flush()
        let checkpoint = try XCTUnwrap(insights.checkpoint(for:conversation))
        let archived = try json(XCTUnwrap(store.readPluginStorage(pluginID:"watch")["conversation.archived"]))
        XCTAssertEqual(archived["episodeId"] as? String,checkpoint.id.uuidString)
        XCTAssertEqual(archived["conversationId"] as? String,conversation.id.uuidString)
        XCTAssertEqual(archived["messageCount"] as? Int,checkpoint.coveredMessageIDs.count)
        XCTAssertNil(archived["turn"])
        XCTAssertFalse(String(describing:archived).contains("private-body"))
        _ = workspace.appendRealtimeVoiceTranscriptMessage(role:.user,text:"private-voice",callID:"call-1",in:conversation.id)
        workspace.appendVoiceCallSummaryMarker(callID:"call-1",durationSeconds:27,turnCount:1,in:conversation.id)
        await workspace.persistence?.value
        for _ in 0..<50 where store.eventStates["watch:call"]?.lastRun == nil {
            try await Task.sleep(for:.milliseconds(10))
        }
        let call = try json(XCTUnwrap(store.readPluginStorage(pluginID:"watch")["voice_call.ended"]))
        XCTAssertEqual(call["callId"] as? String,"call-1")
        XCTAssertEqual(call["durationSec"] as? Int,27)
        XCTAssertEqual(call["turnCount"] as? Int,1)
        XCTAssertNil(call["turn"])
        XCTAssertFalse(String(describing:call).contains("private-voice"))
        let transcript = try await read("search",["query":"private-voice"])
        XCTAssertEqual(try records(transcript).first?["role"] as? String,"voice_transcript")
    }

    func testV3HistoryPermissionAndRevocation() async throws {
        try write(#"""
        {"schema":"amber.plugin.v3","id":"test","name":"Test","permissions":["agent.tools"],
         "capabilities":{"historyRead":true},"tools":[{"name":"read","entry":"read"}]}
        """#)
        try write("function read(){return host.history.list_days({});}",to:"main.js")
        storage.values = [.init(messages:[.init(role:.user,text:"sample",createdAt:now)])]
        _ = try store.executePluginImport(argumentsJSON:args)
        let days = try json(await store.executeTool(qualifiedName:"plugin__test__read",argumentsJSON:"{}"))
        XCTAssertEqual((days["days"] as? [[String:Any]])?.first?["count"] as? Int,1)
        store.approvePluginPermissions(pluginID:"test",permissions:["agent.tools"])
        do {
            _ = try await store.executeTool(qualifiedName:"plugin__test__read",argumentsJSON:"{}")
            XCTFail("Missing history grant")
        } catch { XCTAssertTrue(error.localizedDescription.contains("history.read"),error.localizedDescription) }
    }
}
