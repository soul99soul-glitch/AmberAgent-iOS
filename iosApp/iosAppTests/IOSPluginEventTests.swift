import XCTest
import SwiftUI
@preconcurrency import Shared
@testable import iosApp

@MainActor
final class IOSPluginEventTests: IOSRecipeIntegrationTestCase {
    private func files(_ script: String = "return null;") throws -> [String: Data] {
        [
            "plugin.json": try jsonData([
                "id": "pulse", "name": "Pulse",
                "triggers": [["id": "tick", "kind": "heartbeat", "entry": "triggers/check.js"]],
                "hooks": [
                    ["id": "audit", "event": "after_turn", "handler": "check"],
                    ["id": "active", "event": "on_foreground", "entry": "triggers/check.js"]
                ]
            ]),
            "triggers/check.js": Data(script.utf8),
            "index.js": Data("exports.check = function(input,context){ \(script) };".utf8)
        ]
    }

    func testManifestPathsCronAndLocalQuietHours() throws {
        let store = IOSPluginFileStore(baseDirectory: tempRoot())
        var package = try files()
        func check(_ section: String, _ items: [[String: Any]], _ error: String? = nil,
                   line: UInt = #line) throws {
            package["plugin.json"] = try jsonData(["id": "pulse", "name": "Pulse", section: items])
            if let error {
                XCTAssertThrowsError(try store.validateCandidate(files: package), line: line) { failure in
                    XCTAssertTrue(failure.localizedDescription.contains(error), failure.localizedDescription, line: line)
                }
            } else { XCTAssertNoThrow(try store.validateCandidate(files: package), line: line) }
        }
        let tick = ["id": "x", "kind": "heartbeat", "entry": "triggers/check.js"]
        try check("triggers", [tick])
        try check("hooks", [["id": "a", "event": "after_turn", "handler": "check"]])
        try check("hooks", [], "tools/triggers/hooks")
        try check("triggers", [tick, tick], "triggers[1].id")
        try check("triggers", Array(repeating: tick, count: 6), "最多 5")
        try check("triggers", [["id": "x", "kind": "interval", "intervalMinutes": 4, "entry": "triggers/check.js"]], "triggers[0].intervalMinutes")
        try check("triggers", [["id": "x", "kind": "cron", "cron": "0 25 * * *", "entry": "triggers/check.js"]], "triggers[0].cron")
        try check("hooks", [["id": "a", "event": "after_turn", "handler": "missing"]], "hooks[0].handler")
        try check("hooks", [["id": "a", "event": "after_turn", "entry": "../x.js"]], "hooks[0].entry")
        try check("hooks", [["id": "a", "event": "after_turn", "handler": "check", "timeoutMs": 5001]], "hooks[0].timeoutMs")
        try check("triggers", [["id": "x", "kind": "heartbeat", "entry": "triggers/check.js", "quietHours": ["start":"24:00", "end":"05:00"]]], "quietHours.start")

        package["triggers/check.js"] = Data("return {;".utf8)
        try check("triggers", [tick], "triggers[0].entry")

        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 8 * 3600)!
        let date = try XCTUnwrap(cal.date(from: DateComponents(year: 2026, month: 12, day: 20, hour: 23)))
        let cron = try XCTUnwrap(IOSPluginCron("*/15 7-8 * * 1,3"))
        XCTAssertEqual(cron.next(after: date, calendar: cal), date.addingTimeInterval(8 * 3600))
        XCTAssertNil(IOSPluginCron("*/0 * * * *"))
        XCTAssertNil(IOSPluginCron("* * * *"))
        let quiet = IOSPluginQuietHours(start: "23:00", end: "07:30")
        XCTAssertTrue(quiet.contains(date, calendar: cal))
        XCTAssertTrue(quiet.contains(date.addingTimeInterval(8 * 3600), calendar: cal))
        XCTAssertFalse(quiet.contains(date.addingTimeInterval(8.5 * 3600), calendar: cal))
    }

    func testAgentDryRunImportReadUpdateAndRetry() async throws {
        let root = tempRoot()
        let workspace = makeWorkspaceStore(root: root)
        let store = IOSPluginFileStore(baseDirectory: root)
        let service = IOSPluginToolService(workspaceStore: workspace, pluginStore: store, refreshRegistry: { nil })
        let declarations = ChatStaticToolDeclarationCache.baseBlock1Tools
        for name in ["plugin_test", "plugin_read", "plugin_trigger_control"] {
            XCTAssertEqual(declarations.filter { $0.name == name }.count, 1)
        }
        let schema = try XCTUnwrap(declarations.first { $0.name == "plugin_test" }?.parametersJsonSchema())
        XCTAssertTrue(schema.contains("trigger_id") && schema.contains("mock_context"))
        let directory = "/workspace/pulse"
        let script = """
        if (context !== host.eventContext() || !Object.isFrozen(context) || context.secret) throw Error('context');
        const apiKey = 'sk-FAKEabcdefghi'; storage.set('key','snapshot'); console.log(context.source);
        return {wake:true,mode:'notify',summary:context.turn?.turnId ?? 'ok',context};
        """
        for (path, data) in try files(script) {
            try await seedWorkspaceRecipe(workspace: workspace, json: data, workspacePath: "\(directory)/\(path)")
        }
        let (_, dao) = makeDatabase(root: root)
        let runId = UUID().uuidString
        try await seedDurableRun(runId, dao: dao)
        let runtime = makeRuntime(root: root, ledger: IOSAgentRunLedger(dao: dao), workspaceStore: workspace)
        let args = IOSWorkspaceStore.json([
            "workspace_directory": directory, "hook_event": "after_turn",
            "mock_context": ["secret": "private", "turn": ["turnId": "mock", "body": "private"]] as [String: Any]
        ])
        let call = makeRecipeToolCall(name: "plugin_test", input: args)
        let result = await executeRecipeCall(runtime: runtime, toolCall: call, snapshot: nil, bridge: nil, runId: runId)
        guard case .completed(let messages) = result else { return XCTFail("dry run did not return") }
        let output = try XCTUnwrap(toolOutputText(in: messages, toolCallId: call.toolCallId))
        let obj = try XCTUnwrap(parse(output))
        XCTAssertEqual(obj["dryRun"] as? Bool, true, output)
        XCTAssertEqual((obj["wakeDecision"] as? [String: Any])?["summary"] as? String, "mock", output)
        XCTAssertFalse(output.contains("private"))
        let test = await service.execute(toolName: "plugin_test", arguments: #"{"workspace_directory":"/workspace/pulse","trigger_id":"tick"}"#)
        XCTAssertTrue(test.contains("dry_run"), test)
        XCTAssertTrue(try store.eventStates().isEmpty)
        let prepared = try service.preparePluginImport(arguments: #"{"workspace_directory":"/workspace/pulse"}"#)
        _ = try await service.applyPreparedPluginImport(prepared)
        let kv = IOSPluginKVStore(baseDirectory: root, pluginId: "pulse")
        XCTAssertNil(kv.get(key: "key"))
        XCTAssertNil(kv.set(key: "key", valueJSON: #""keep-secret""#))
        let read = await service.execute(toolName: "plugin_read", arguments: #"{"plugin_id":"pulse"}"#)
        XCTAssertTrue(read.contains("index.js") && read.contains("plugin.json") && read.contains("events"), read)
        XCTAssertFalse(read.contains("keep-secret"))
        XCTAssertFalse(read.contains("FAKEabcdefghi"))
        let bad = await service.execute(toolName: "plugin_trigger_control", arguments: #"{"action":"update","plugin_id":"pulse","trigger_id":"tick","interval_minutes":2}"#)
        XCTAssertEqual(try parse(bad)?["ok"] as? Bool, false)
        let update = await service.execute(toolName: "plugin_trigger_control", arguments: #"{"action":"update","plugin_id":"pulse","trigger_id":"tick","interval_minutes":10,"cooldown_minutes":3}"#)
        let disk = IOSPluginFileStore(baseDirectory: root)
        let state = try XCTUnwrap(disk.eventStates().first { $0.id == "tick" })
        XCTAssertEqual(state.intervalMinutes, 10, update)
        XCTAssertEqual(state.cooldownMinutes, 3)
        _ = try state.change("disable", args: [:], store: disk)
        let status = await service.execute(toolName: "plugin_trigger_control", arguments: #"{"action":"status","trigger_id":"tick"}"#)
        XCTAssertEqual((try parse(status)?["events"] as? [[String: Any]])?.first?["enabled"] as? Bool, false)
        let newData = Data("storage.set('real',true); return false;".utf8)
        try await seedWorkspaceRecipe(workspace: workspace, json: newData, workspacePath: "\(directory)/triggers/check.js")
        _ = try await service.applyPreparedPluginImport(service.preparePluginImport(arguments: #"{"workspace_directory":"/workspace/pulse"}"#))
        let run = await service.execute(toolName: "plugin_trigger_control", arguments: #"{"action":"run_now","trigger_id":"tick","plugin_id":"pulse"}"#)
        XCTAssertEqual(try parse(run)?["lastResult"] as? String, "silent", run)
        XCTAssertEqual(kv.get(key: "real"), "true")
        XCTAssertEqual(kv.get(key: "key"), #""keep-secret""#)
    }

    func testPluginDetailRendersInstalledEvents() async throws {
        let plugins = IOSPluginFileStore(baseDirectory: tempRoot())
        try plugins.applyPlugin(files: files())
        let host = UIHostingController(rootView: PluginDetailView(pluginId: "pulse", store: plugins)
            .environment(\.locale, Locale(identifier: "zh_Hans")))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let previous = scene.windows.first(where: \.isKeyWindow)
        defer { window.isHidden = true; previous?.makeKey() }
        window.rootViewController = host
        window.makeKeyAndVisible()
        try await Task.sleep(for: .milliseconds(200))
        let tick = try XCTUnwrap(plugins.eventStates().first { $0.id == "tick" })
        _ = try tick.change("disable", args: [:], store: plugins)
        try await Task.sleep(for: .milliseconds(200))
        host.view.layoutIfNeeded()
        let snapshot = UIGraphicsImageRenderer(bounds: host.view.bounds).image { _ in
            host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true)
        }
        let attachment = XCTAttachment(image: snapshot)
        attachment.name = "plugin-detail"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testSDKTemplateAndCronOverride() async throws {
        let root = tempRoot()
        let plugins = IOSPluginFileStore(baseDirectory: root)
        let example = IOSPluginDevelopmentSDK.heartbeatExample()
        let files = try XCTUnwrap(example["files"] as? [String: Any])
        var data: [String: Data] = [:]
        for (path, value) in files {
            data[path] = try (value as? String).map { Data($0.utf8) } ?? JSONSerialization.data(withJSONObject: value)
        }
        try plugins.applyPlugin(files: data)
        let tick = try XCTUnwrap(plugins.eventStates().first { $0.id == "pulse" })
        let first = try await IOSPluginEventRunner.run(tick, store: plugins, now: Date()) { wake, _ in
            XCTAssertEqual(wake.mode, "feed")
        }
        XCTAssertEqual(first.lastResult, "woke")
        let second = try await IOSPluginEventRunner.run(first, store: plugins, now: Date()) { _, _ in XCTFail() }
        XCTAssertEqual(second.lastResult, "silent")
        data["plugin.json"] = try jsonData([
            "id": "sentinel", "name": "Pulse",
            "triggers": [["id": "cron", "kind": "cron", "entry": "triggers/pulse.js", "cron": "0 8 * * *"]]
        ])
        try plugins.applyPlugin(files: data)
        let cron = try XCTUnwrap(plugins.eventStates().first)
        let updated = try cron.change("update", args: ["cron": "0 9 * * *", "quiet_hours": ["start":"23:00", "end":"07:30"]], store: plugins)
        XCTAssertEqual(updated.quietHours?.end, "07:30")
        XCTAssertEqual(try plugins.eventStates().first?.cron, "0 9 * * *")
        let disabled = try updated.change("disable", args: [:], store: plugins)
        XCTAssertNil(disabled.nextRunAtMs)
        XCTAssertNotNil(try disabled.change("enable", args: [:], store: plugins).nextRunAtMs)
    }

    func testDeliveryRoutesAndDeidentifiedAgentPayload() async throws {
        let root = tempRoot()
        let plugins = IOSPluginFileStore(baseDirectory: root)
        try plugins.applyPlugin(files: files())
        let state = try XCTUnwrap(plugins.eventStates().first)
        let tasks = IOSWakeTaskStore(fileURL: root.appendingPathComponent("tasks.json"))
        let notifications = WakeNotificationCenter()
        let scheduler = IOSWakeScheduler(store: tasks, pluginStore: plugins, notifications: notifications)
        let notes = AgentNotesStore(storageFileURL: nil)
        let anchor = UUID().uuidString
        for mode in ["feed", "notify", "agent"] {
            let wake = try XCTUnwrap(IOSPluginWake([
                "wake": true, "mode": mode, "summary": "更新", "payload": ["apiKey": "private", "price": 11]
            ]))
            try await scheduler.deliverPluginWake(wake, name: "哨兵", state: state, conversationId: anchor, notes: notes)
            XCTAssertEqual(tasks.tasks.count, mode == "agent" ? 1 : 0)
        }
        XCTAssertEqual(notifications.addCount, 1)
        XCTAssertEqual(notes.state.notes.count, 2)
        let task = try XCTUnwrap(tasks.tasks.first)
        XCTAssertEqual(task.conversationID, anchor)
        XCTAssertFalse(task.prompt.contains("private"))
        XCTAssertTrue(task.prompt.contains("11"))
    }

    func testSuppressionAndReentry() async throws {
        let store = IOSPluginFileStore(baseDirectory: tempRoot())
        try store.applyPlugin(files: files("return {wake:true,dedupeKey:'one'};"))
        let initial = try XCTUnwrap(store.eventStates().first { $0.id == "audit" })
        let date = Date()
        let suppressed = try await IOSPluginEventRunner.run(initial, store: store, now: date, scheduled: true) { _, _ in XCTFail() }
        XCTAssertEqual(suppressed.reason, "suppressed_recursion")
        let woke = try await IOSPluginEventRunner.run(suppressed, store: store, now: date) { _, _ in
            do {
                _ = try await IOSPluginEventRunner.run(suppressed, store: store, now: date) { _, _ in XCTFail() }
                XCTFail("re-entered")
            } catch { XCTAssertTrue(error.localizedDescription.contains("already_running")) }
        }
        XCTAssertEqual(woke.lastResult, "woke")
        let dup = try await IOSPluginEventRunner.run(woke, store: store, now: date) { _, _ in XCTFail() }
        XCTAssertEqual(dup.reason, "suppressed_dedupe")
        let wake = try XCTUnwrap(IOSPluginWake(["wake": true, "summary": String(repeating: "a", count: 400), "payload": ["v": String(repeating: "界", count: 2000)]]))
        XCTAssertEqual(wake.payload, "{}")
        XCTAssertEqual(wake.summary.count, 240)
        XCTAssertEqual(wake.suppression(dup, now: date, scheduled: false), "suppressed_cooldown")
        var quiet = initial
        quiet.quietHours = IOSPluginQuietHours(start: "23:00", end: "07:30")
        let midnight = Calendar.current.startOfDay(for: date)
        XCTAssertEqual(wake.suppression(quiet, now: midnight, scheduled: false), "suppressed_quiet_hours")
        XCTAssertNil(try IOSPluginWake(["wake": true, "urgency": "high"])?.suppression(quiet, now: midnight, scheduled: false))
        XCTAssertNil(try IOSPluginWake(["wake": 1]))
    }

    func testHostApprovalDeniedBackoffAndHotReset() async throws {
        let store = IOSPluginFileStore(baseDirectory: tempRoot())
        var files = try sideEffectScriptPluginFiles()
        var manifest = try XCTUnwrap(JSONSerialization.jsonObject(with: files["plugin.json"]!) as? [String: Any])
        manifest["triggers"] = [["id": "writer", "kind": "heartbeat", "handler": "write_note"]]
        files["plugin.json"] = try jsonData(manifest)
        try store.applyPlugin(files: files)
        var state = try XCTUnwrap(store.eventStates().first)
        let date = Date()
        for _ in 0..<3 {
            state = try await IOSPluginEventRunner.run(state, store: store, now: date) { _, _ in XCTFail() }
            XCTAssertEqual(state.reason, "background_approval_denied")
        }
        XCTAssertEqual(state.consecutiveFailures, 3)
        XCTAssertEqual(state.backoffUntilMs, date.addingTimeInterval(3600).pluginMs)
        let unchanged = try await IOSPluginEventRunner.run(state, store: store, now: date) { _, _ in XCTFail() }
        XCTAssertEqual(state, unchanged)
        try store.applyPlugin(files: files)
        let reset = try XCTUnwrap(store.eventStates().first)
        XCTAssertNil(reset.backoffUntilMs)
        XCTAssertEqual(reset.consecutiveFailures, 0)
        XCTAssertThrowsError(try store.saveEvent(state, replacing: state))
    }

    func testSchedulerDueBackgroundAndForegroundThrottle() async throws {
        let root = tempRoot()
        let plugins = IOSPluginFileStore(baseDirectory: root)
        try plugins.applyPlugin(files: files("storage.set(context.triggerId ?? context.hookEvent,context.firedAtMs);"))
        let store = IOSWakeTaskStore(fileURL: root.appendingPathComponent("wake.json"))
        let first = try XCTUnwrap(plugins.eventStates().first { $0.id == "tick" }?.nextRunAtMs)
        var date = Date(timeIntervalSince1970: Double(first) / 1000 + 1)
        var submitted: Date?
        let scheduler = IOSWakeScheduler(store: store, now: { date }, pluginStore: plugins, submitSystem: { submitted = $0 })
        await scheduler.refreshScheduling()
        XCTAssertEqual(submitted?.pluginMs, first)
        let success = await scheduler.performBackgroundWake()
        XCTAssertTrue(success)
        let kv = IOSPluginKVStore(baseDirectory: root, pluginId: "pulse")
        XCTAssertEqual(kv.get(key: "tick"), String(date.pluginMs))
        XCTAssertTrue(store.tasks.isEmpty)
        await scheduler.applicationBecameActive()
        let active = kv.get(key: "on_foreground")
        XCTAssertNotNil(active)
        date = date.addingTimeInterval(59)
        await scheduler.applicationBecameActive()
        XCTAssertEqual(kv.get(key: "on_foreground"), active)
        date = date.addingTimeInterval(2)
        await scheduler.applicationBecameActive()
        XCTAssertNotEqual(kv.get(key: "on_foreground"), active)
    }

    func testNetworkDryRunRequiresApprovalForExactCandidate() async throws {
        let root = tempRoot()
        let workspace = makeWorkspaceStore(root: root)
        let runtime = makeRuntime(root: root, ledger: IOSRunEventLogLedger(log: IOSRunEventLog()), workspaceStore: workspace)
        let directory = "/workspace/net_probe"
        let manifest = try jsonData([
            "id": "net_probe", "name": "Probe", "capabilities": ["networkDomains": ["example.com"]],
            "hooks": [["id": "audit", "event": "after_turn", "entry": "hooks/audit.js"]]
        ])
        let path = "\(directory)/hooks/audit.js"
        try await seedWorkspaceRecipe(workspace: workspace, json: manifest, workspacePath: "\(directory)/plugin.json")
        try await seedWorkspaceRecipe(workspace: workspace, json: Data("return 1;".utf8), workspacePath: path)
        let args = #"{"workspace_directory":"/workspace/net_probe","hook_event":"after_turn"}"#
        let runId = UUID().uuidString
        for changed in [false, true] {
            let call = makeRecipeToolCall(name: "plugin_test", input: args)
            let result = await executeRecipeCall(runtime: runtime, toolCall: call, snapshot: nil, bridge: nil, runId: runId)
            guard case .waitingForApproval(.mcp(let request)) = result else { return XCTFail("联网候选包未请求确认") }
            XCTAssertTrue(request.reason.contains("example.com"))
            if changed {
                try await seedWorkspaceRecipe(workspace: workspace, json: Data("return 2;".utf8), workspacePath: path)
            }
            let messages = await runtime.finishMcpApproval(pending: pendingContext(for: call, runId: runId), allow: true)
            let output = try XCTUnwrap(toolOutputText(in: messages, toolCallId: call.toolCallId))
            XCTAssertEqual(try parse(output)?["ok"] as? Bool, !changed, output)
            if !changed { XCTAssertEqual(try parse(output)?["rawResult"] as? Int, 1) }
        }
        let full = IOSExecutionPolicySnapshot(capabilityPolicies: [:], globalAutoApproveEnabled: true,
            highRiskAutoApproveEnabled: true, execJavaScriptEnabled: false, webSearchEnabled: true)
        let call = makeRecipeToolCall(name: "plugin_test", input: args)
        let result = await executeRecipeCall(runtime: runtime, toolCall: call, snapshot: nil, bridge: nil,
                                             runId: runId, executionPolicy: full)
        guard case .completed(let messages) = result else { return XCTFail("完全托管未执行试运行") }
        let output = try XCTUnwrap(toolOutputText(in: messages, toolCallId: call.toolCallId))
        XCTAssertEqual(try parse(output)?["rawResult"] as? Int, 2, output)
    }

    func testBackgroundCatalogRestoresSwiftPluginSchemaAndFrozenNames() throws {
        let names = ["plugin_read", "runtime_status", "plugin_test", "plugin_trigger_control"]
        let legacy = ToolKt.iosToolDeclarations(names: ["plugin_test"])
        let visible = IOSChatBackgroundGenerationCoordinator.rehydratedVisibleTools(
            names: names, legacyTools: legacy, additionalDeclarations: legacy
        )
        XCTAssertEqual(visible.map(\.name), names)
        let bridge = IOSChatBackgroundGenerationCoordinator.makeBackgroundToolExposureBridge(
            fullToolNames: names, handoffVisibleTools: visible, additionalDeclarations: legacy
        )
        let rebuilt = bridge.fullToolDeclarations()
        // IosToolExposureBridge adds its own discovery tool to the full catalog.
        XCTAssertEqual(rebuilt.map(\.name).sorted(), (names + ["tool_search"]).sorted())
        for tools in [visible, rebuilt] {
            let schema = try XCTUnwrap(tools.first { $0.name == "plugin_test" }?.parametersJsonSchema())
            for field in ["trigger_id", "hook_event", "mock_context"] { XCTAssertTrue(schema.contains(field), schema) }
        }
    }

    func testFailureBackoffRespectsWeeklyScheduleCronAndEventOnlyHooks() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let friday = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 12, day: 18, hour: 10)))
        func failed(_ fields: [String: Any]) throws -> IOSPluginEventState {
            var data = fields
            data["id"] = "tick"
            let item = try JSONDecoder().decode(IOSPluginEvent.self, from: jsonData(data))
            var state = IOSPluginEventState(pluginId: "pulse", hash: "hash", item: item, now: friday, previous: nil)
            for _ in 0..<3 { state.finish("failed", reason: "timeout", at: friday) }
            return state
        }
        let weekly = try failed(["kind": "interval", "intervalMinutes": 10080])
        XCTAssertEqual(weekly.nextRunAtMs, friday.addingTimeInterval(7 * 86400).pluginMs)
        let weekday = try failed(["kind": "cron", "cron": "0 9 * * MON-FRI"])
        XCTAssertEqual(weekday.nextRunAtMs, calendar.date(from: DateComponents(year: 2026, month: 12, day: 21, hour: 9))?.pluginMs)
        let frequent = try failed(["kind": "cron", "cron": "5,16 * * * *"])
        XCTAssertEqual(frequent.nextRunAtMs, friday.addingTimeInterval(16 * 60).pluginMs)
        let hook = try failed(["event": "after_turn"])
        XCTAssertNotNil(hook.backoffUntilMs)
        XCTAssertNil(hook.nextRunAtMs)
    }

    func testNotifyDeniedRecordsOnceAndSystemErrorDoesNotWriteNote() async throws {
        let root = tempRoot()
        let plugins = IOSPluginFileStore(baseDirectory: root)
        try plugins.applyPlugin(files: files("return {wake:true, mode:'notify', dedupeKey:'one'};"))
        let tick = try XCTUnwrap(plugins.eventStates().first { $0.id == "tick" })
        let center = WakeNotificationCenter()
        let notes = AgentNotesStore(storageFileURL: nil)
        let scheduler = IOSWakeScheduler(store: IOSWakeTaskStore(fileURL: root.appendingPathComponent("wake.json")),
                                         pluginStore: plugins, notifications: center)
        let now = Date()
        func run(_ state: IOSPluginEventState) async throws -> IOSPluginEventState {
            try await IOSPluginEventRunner.run(state, store: plugins, now: now) { wake, name in
                try await scheduler.deliverPluginWake(wake, name: name, state: state, notes: notes)
            }
        }
        center.addError = IOSWakeError.invalid("submission_failed")
        let failed = try await run(tick)
        XCTAssertEqual(failed.lastResult, "failed")
        XCTAssertTrue(notes.state.notes.isEmpty)
        center.permission = .denied
        let recorded = try await run(failed)
        XCTAssertEqual(recorded.lastResult, "woke")
        XCTAssertEqual(recorded.lastWakeAtMs, now.pluginMs)
        XCTAssertEqual(recorded.consecutiveFailures, 0)
        let suppressed = try await run(recorded)
        XCTAssertEqual(suppressed.reason, "suppressed_dedupe")
        XCTAssertEqual(notes.state.notes.count, 1)
        XCTAssertEqual(center.addCount, 0)
    }

    func testDamagedPackageAndMismatchedHashAdvanceDueTrigger() async throws {
        for file in ["plugin.json", "triggers/check.js"] {
            let root = tempRoot()
            let plugins = IOSPluginFileStore(baseDirectory: root)
            try plugins.applyPlugin(files: files())
            let initial = try XCTUnwrap(plugins.eventStates().first { $0.id == "tick" })
            let due = try XCTUnwrap(initial.nextRunAtMs)
            let now = Date(timeIntervalSince1970: Double(due) / 1000 + 1)
            try Data("return true;".utf8).write(to: root.appendingPathComponent("plugins/pulse/\(file)"))
            var submitted: Date?
            let scheduler = IOSWakeScheduler(store: IOSWakeTaskStore(fileURL: root.appendingPathComponent("wake.json")),
                now: { now }, pluginStore: plugins, submitSystem: { submitted = $0 })
            _ = await scheduler.runDueTasks()
            let failed = try XCTUnwrap(plugins.eventStates().first { $0.id == "tick" })
            XCTAssertEqual(failed.lastResult, "failed")
            XCTAssertEqual(failed.nextRunAtMs, now.addingTimeInterval(1800).pluginMs)
            XCTAssertEqual(submitted?.pluginMs, failed.nextRunAtMs)
            _ = await scheduler.runDueTasks()
            XCTAssertEqual(try plugins.eventStates().first { $0.id == "tick" }, failed)
        }
    }
}
