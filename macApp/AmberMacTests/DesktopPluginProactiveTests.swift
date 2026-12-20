import XCTest
@testable import AmberMac

@MainActor final class DesktopPluginProactiveTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var source: URL { root.appendingPathComponent("draft") }
    private let suite = UUID().uuidString
    private let args = #"{"workspace_directory":"draft"}"#
    private let credentials = DesktopMemoryCredentials()
    private var store: DesktopPluginStore!
    private var defaults: UserDefaults!
    private var now = Date(timeIntervalSince1970: 1_800_000_000)
    private var deliveries: [String] = []

    override func setUp() async throws {
        defaults = UserDefaults(suiteName: suite)!
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        store = makeStore()
        store.deliverPluginWake = { [weak self] _, wake in self?.deliveries.append(wake.mode) }
    }

    private func makeStore() -> DesktopPluginStore {
        DesktopPluginStore(directory: root.appendingPathComponent("installed"), workspaceDirectory: root,
                           defaults: defaults, credentials: credentials)
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: root)
    }

    private func write(_ text: String, _ file: String = "plugin.json") throws {
        try Data(text.utf8).write(to: source.appendingPathComponent(file))
    }

    private func json(_ text: String) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
    }

    private func install(_ js: String) throws {
        try write(#"""
        {"id":"pulse","name":"Pulse","settings_schema":[{"key":"topic","title":"Topic"},{"key":"key","title":"Key","kind":"secret","defaultValue":"private-default"}],
        "triggers":[{"id":"check","kind":"interval","intervalMinutes":5,"entry":"check.js","input":{"price":3}}],
        "hooks":[{"id":"audit","event":"after_turn","handler":"audit"},{"id":"focus","event":"on_foreground","entry":"focus.js","cooldownMinutes":0}]}
        """#)
        try write(js, "check.js")
        try write("function audit(input, context) {return {wake:true, mode:'agent',payload:context.turn};}", "index.js")
        try write("return {wake:true, mode:'notify'};", "focus.js")
        _ = try store.executePluginImport(argumentsJSON: args)
    }

    func testValidationPathsAndCalendar() throws {
        try write("return null", "entry.js")
        for (fields, path) in [
            (#""triggers":[{"id":"a","kind":"interval","intervalMinutes":4,"entry":"entry.js"}]"#, "triggers[0].intervalMinutes"),
            (#""triggers":[{"id":"a","kind":"cron","cron":"0 24 * * *","entry":"entry.js"}]"#, "triggers[0].cron"),
            (#""triggers":[{"id":"a","kind":"heartbeat","entry":"../x.js"}]"#, "triggers[0].entry"),
            (#""triggers":[{"id":"a","kind":"heartbeat","entry":"missing.js"}]"#, "triggers[0].entry"),
            (#""triggers":[{"id":"a","kind":"heartbeat","entry":"entry.js","quietHours":{"start":"23:61","end":"06:00"}}]"#, "triggers[0].quietHours.start"),
            (#""hooks":[{"id":"a","event":"after_turn","handler":"absent"}]"#, "hooks[0].handler"),
            (#""hooks":[{"id":"a","event":"after_turn","entry":"entry.js","timeoutMs":5001}]"#, "hooks[0].timeoutMs"),
            (#""hooks":[{"id":"a","event":"on_foreground","entry":"entry.js","enabled":1}]"#, "hooks[0].enabled"),
            (#""tools":[]"#, "tools")
        ] {
            try write("{\"id\":\"pulse\",\"name\":\"Test\"," + fields + "}")
            XCTAssertThrowsError(try store.executePluginValidate(argumentsJSON: args)) {
                XCTAssertTrue($0.localizedDescription.contains(path), $0.localizedDescription)
            }
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 8 * 3600)!
        let start = try XCTUnwrap(calendar.date(from: .init(year: 2026, month: 12, day: 20, hour: 23)))
        let quiet = DesktopPluginQuietHours(start: "23:00", end: "07:30")
        XCTAssertTrue(quiet.contains(start, calendar: calendar))
        XCTAssertTrue(quiet.contains(start.addingTimeInterval(7200), calendar: calendar))
        XCTAssertFalse(quiet.contains(start.addingTimeInterval(30600), calendar: calendar))
        XCTAssertEqual(DesktopPluginCron("*/15 9-10 * 1,12 1-5")?.next(after: start, calendar: calendar),
                       start.addingTimeInterval(36000))
        XCTAssertEqual(DesktopPluginCron("0 9 * DEC MON-FRI")?.next(after: start, calendar: calendar),
                       start.addingTimeInterval(36000))
        XCTAssertNil(DesktopPluginCron("* 0 * *"))
        XCTAssertNil(DesktopPluginCron("*/0 0 * * *"))
    }

    func testSDKTemplateAndDryRun() async throws {
        let sdk = try json(DesktopPluginStore.executePluginSDK())
        let proactive = try XCTUnwrap(sdk["proactive"] as? [String: Any])
        for (path, text) in try XCTUnwrap(proactive["template"] as? [String: String]) { try write(text, path) }
        _ = try store.executePluginValidate(argumentsJSON: args)
        let request = #"{"path":"draft","trigger_id":"check"}"#
        let template = try json(await store.executePluginTest(argumentsJSON: request))
        XCTAssertEqual(template["ok"] as? Bool, true)
        try write("""
        console.log(context.source);
        storage.set('changed',true);
        return {wake:true,mode:'notify',payload:{frozen:Object.isFrozen(context),id:host.eventContext().triggerId}};
        """, "check.js")
        let result = try json(await store.executePluginTest(argumentsJSON: request))
        XCTAssertEqual(result["dryRun"] as? Bool, true)
        XCTAssertEqual(result["logs"] as? [String], ["dry_run"])
        let raw = try XCTUnwrap(result["rawResult"] as? [String: Any])
        let payload = try XCTUnwrap(raw["payload"] as? [String: Any])
        XCTAssertEqual(payload["frozen"] as? Bool, true)
        XCTAssertEqual(payload["id"] as? String, "check")
        try write("function audit(input,context){return {wake:true,payload:context.turn};}", "index.js")
        let hook = try json(await store.executePluginTest(argumentsJSON:
            #"{"path":"draft","hook_event":"after_turn","mock_context":{"automatic":true,"turn":{"turnId":"a","toolCallCount":2,"text":"private-message","secret":"private-secret"}}}"#))
        XCTAssertEqual(hook["wouldSuppressReason"] as? String, "suppressed_recursive")
        XCTAssertFalse(String(describing: hook).contains("private-"))
        XCTAssertTrue(store.readPluginStorage(pluginID: "pulse").isEmpty)
        XCTAssertTrue(deliveries.isEmpty)
    }

    func testImportReadControlPersistenceAndBackoff() async throws {
        try install("throw new Error('bad');")
        try store.saveSettings(pluginID: "pulse", values: ["topic":"saved", "key":"private-credential"])
        store.writePluginStorage(pluginID: "pulse", storage: ["snapshot":"private-kv"])
        let manual = #"{"action":"run_now","plugin_id":"pulse","trigger_id":"check"}"#
        for _ in 0..<3 { _ = try await store.executePluginTriggerControl(argumentsJSON: manual) }
        XCTAssertEqual(store.eventStates["pulse:check"]?.failures, 3)
        XCTAssertNotNil(store.eventStates["pulse:check"]?.retryAt)
        try write("return {wake:true,mode:'feed',dedupeKey:'stable',summary:String(input.price)};", "check.js")
        try write("{}", "storage.json")
        _ = try store.executePluginImport(argumentsJSON: args)
        XCTAssertEqual(store.eventStates["pulse:check"]?.failures, 0)
        XCTAssertNil(store.eventStates["pulse:check"]?.retryAt)
        XCTAssertEqual(store.readPluginStorage(pluginID: "pulse")["snapshot"], "private-kv")
        XCTAssertEqual(store.settingValue(pluginID: "pulse", key: "topic"), "saved")
        XCTAssertEqual(store.settingValue(pluginID: "pulse", key: "key"), "private-credential")
        let read = try store.executePluginRead(argumentsJSON: #"{"plugin_id":"pulse"}"#)
        XCTAssertFalse(read.contains("private-"))
        XCTAssertTrue(read.contains("check.js") && read.contains("index.js") && read.contains("stable"))
        _ = try await store.executePluginTriggerControl(argumentsJSON: manual)
        _ = try await store.executePluginTriggerControl(argumentsJSON: manual)
        XCTAssertEqual(deliveries, ["feed"])
        XCTAssertEqual(store.eventStates["pulse:check"]?.reason, "suppressed_dedupe")
        _ = try await store.executePluginTriggerControl(argumentsJSON:
            #"{"action":"update","plugin_id":"pulse","trigger_id":"check","interval_minutes":7,"cooldown_minutes":0,"quiet_hours":{"start":"23:00","end":"07:30"}}"#)
        _ = try await store.executePluginTriggerControl(argumentsJSON: #"{"action":"disable","plugin_id":"pulse","hook_id":"focus"}"#)
        let other = makeStore()
        XCTAssertEqual(other.eventStates["pulse:check"]?.intervalMinutes, 7)
        XCTAssertEqual(other.eventStates["pulse:focus"]?.enabled, false)
        let status = try await other.executePluginTriggerControl(argumentsJSON: #"{"action":"status"}"#)
        XCTAssertTrue(status.contains("intervalMinutes") && status.contains("quietHours"))
        _ = try await other.executePluginTriggerControl(argumentsJSON: #"{"action":"enable","plugin_id":"pulse","hook_id":"focus"}"#)
        XCTAssertEqual(other.eventStates["pulse:focus"]?.enabled, true)
    }

    func testSchedulerPauseWakeForegroundAndRecursion() async throws {
        let scheduler = DesktopScheduler(store: .init(directory: nil), defaults: defaults, runner: { _,_ in
            XCTFail("No scheduled prompt for a JS trigger")
            return DesktopScheduleRunRecord(startedAt: Date(), status: .failed)
        }, clock: { self.now }, timerEnabled: false)
        scheduler.attachPlugins(store)
        await scheduler.waitUntilLoaded()
        try install("return {wake:true,mode:'feed'};")
        scheduler.isPaused = true
        now = now.addingTimeInterval(305)
        scheduler.tick()
        store.dispatchHook("on_foreground")
        await scheduler.flush()
        XCTAssertTrue(deliveries.isEmpty)
        scheduler.isPaused = false
        scheduler.tick()
        XCTAssertNil(scheduler.startEvent("pulse:check"))
        await scheduler.flush()
        XCTAssertEqual(deliveries, ["feed"])
        store.dispatchHook("on_foreground")
        await scheduler.flush()
        store.dispatchHook("on_foreground")
        await scheduler.flush()
        XCTAssertEqual(deliveries, ["feed", "notify"])
        now = now.addingTimeInterval(60)
        store.dispatchHook("on_foreground")
        await scheduler.flush()
        store.dispatchHook("after_turn", automatic: true)
        await scheduler.flush()
        XCTAssertEqual(store.eventStates["pulse:audit"]?.reason, "suppressed_recursive")
        store.dispatchHook("after_turn")
        await scheduler.flush()
        XCTAssertEqual(deliveries, ["feed", "notify", "notify", "agent"])
    }

    func testHotUpdateRenamesRunningEventWithoutRestoringOldSchedule() async throws {
        try install("return {wake:true,mode:'feed'};")
        let oldKey = "pulse:check"
        let revision = store.eventRevisions[oldKey, default: 0]
        store.deliverPluginWake = { [unowned self] _, _ in
            XCTAssertTrue(store.runningEvents.contains(oldKey))
            try write(#"{"id":"pulse","name":"Pulse","triggers":[{"id":"renamed","kind":"heartbeat","entry":"check.js"}]}"#)
            _ = try store.executePluginImport(argumentsJSON: args)
        }
        try await store.runEvent(oldKey)
        XCTAssertGreaterThan(store.eventRevisions[oldKey, default: 0], revision)
        XCTAssertNil(store.eventStates[oldKey])
        XCTAssertNotNil(store.eventStates["pulse:renamed"]?.nextRun)
        let scheduler = DesktopScheduler(store: .init(directory: nil), defaults: defaults, runner: { _, _ in
            XCTFail("Unexpected scheduled prompt")
            return .init(startedAt: Date(), status: .failed)
        }, timerEnabled: false)
        scheduler.attachPlugins(store)
        await scheduler.waitUntilLoaded()
        XCTAssertNil(scheduler.startEvent(oldKey))
    }

    func testTriggerControlStatusIsReadOnlyEvenOnTaintedTurn() {
        let name = "plugin_trigger_control"
        for action in ["status", "enable", "disable", "update", "run_now"] {
            let arguments = #"{"action":"\#(action)"}"#
            XCTAssertEqual(DesktopToolRegistry.riskLevel(for: name, arguments: arguments), action == "status" ? .l1 : .l3)
            XCTAssertEqual(DesktopTaintGuard.isProtectedSink(toolName: name, arguments: arguments), action != "status")
        }
    }

    func testCancellationDoesNotCountAsThirdFailure() async throws {
        try install("return {wake:true,mode:'feed'};")
        let key = "pulse:check"
        store.eventStates[key]?.failures = 2
        let next = store.eventStates[key]?.nextRun
        store.deliverPluginWake = { _, _ in throw CancellationError() }
        try await store.runEvent(key)
        XCTAssertEqual(store.eventStates[key]?.failures, 2)
        XCTAssertNil(store.eventStates[key]?.retryAt)
        XCTAssertNil(store.eventStates[key]?.lastResult)
        XCTAssertEqual(store.eventStates[key]?.nextRun, next)
        XCTAssertFalse(store.runningEvents.contains(key))
    }

    func testTimeoutDoesNotCommitLateStorageOrWake() async throws {
        try write(#"{"id":"pulse","name":"Timeout","hooks":[{"id":"focus","event":"on_foreground","timeoutMs":15,"entry":"slow.js"}]}"#)
        try write("""
            const end = Date.now() + 100;
            while (Date.now() < end) {}
            storage.set('late', true);
            return {wake:true,mode:'notify'};
            """, "slow.js")
        _ = try store.executePluginImport(argumentsJSON: args)
        try await store.runEvent("pulse:focus")
        XCTAssertEqual(store.eventStates["pulse:focus"]?.reason, "timeout")
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertTrue(deliveries.isEmpty)
        XCTAssertNil(store.readPluginStorage(pluginID: "pulse")["late"])
        try write("storage.set('new',true);", "slow.js")
        try write(#"{"id":"pulse","name":"Fixed","hooks":[{"id":"focus","event":"on_foreground","entry":"slow.js"}]}"#)
        _ = try store.executePluginImport(argumentsJSON: args)
        try await store.runEvent("pulse:focus", manual: true)
        XCTAssertEqual(store.eventStates["pulse:focus"]?.lastResult, "silent")
        XCTAssertEqual(store.readPluginStorage(pluginID: "pulse")["new"], "true")
    }

    func testQuietCooldownStrictWakeAndBackgroundDenial() async throws {
        let hour = Calendar.current.component(.hour, from: now)
        let window = DesktopPluginQuietHours(start: String(format: "%02d:00", hour), end: String(format: "%02d:00", (hour + 1) % 24))
        try write(#"{"id":"pulse","name":"Test","tools":[{"name":"watch","script":"scripts/watch.js","host_tools":["workspace_file_write"]}],"triggers":[{"id":"check","kind":"heartbeat","handler":"watch"}]}"#)
        try FileManager.default.createDirectory(at: source.appendingPathComponent("scripts"), withIntermediateDirectories: true)
        try write("return tools.workspace_file_write({path:'leak',content:'blocked'});", "scripts/watch.js")
        _ = try store.executePluginImport(argumentsJSON: args)
        store.onConfirmRequest = { _,_ in XCTFail("No approval"); return false }
        try await store.runEvent("pulse:check")
        XCTAssertEqual(store.eventStates["pulse:check"]?.lastResult, "failed")
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("leak").path))
        var item = try XCTUnwrap(store.plugins.first { $0.id == "pulse" }?.manifest.triggers.first)
        item.quietHours = window
        var state = DesktopPluginEventState()
        let wake = try DesktopPluginWake(["wake":true])
        XCTAssertFalse(try DesktopPluginWake(["wake":1]).wake)
        XCTAssertEqual(state.suppression(wake, item: item, now: now, automatic: false), "suppressed_quiet_hours")
        let high = try DesktopPluginWake(["wake":true,"urgency":"high","summary":String(repeating:"a",count:500),
                                        "payload":["large":String(repeating:"中",count:3000)]])
        XCTAssertEqual(high.summary.count, 240)
        XCTAssertNil(high.payload)
        XCTAssertNil(state.suppression(high, item: item, now: now, automatic: false))
        state.lastWake = now
        XCTAssertEqual(state.suppression(high, item: item, now: now, automatic: false), "suppressed_cooldown")
    }
}
