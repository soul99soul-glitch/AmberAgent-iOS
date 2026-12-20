import Foundation
@preconcurrency import Shared

extension IOSPluginToolCatalog {
    @MainActor static var declarations: [Tool] {
        let native = [
            ("plugin_read", "回读已装插件源码、清单与触发状态，不读取 KV。",
             #"{"type":"object","properties":{"plugin_id":{"type":"string"}},"required":["plugin_id"]}"#, "pure"),
            ("plugin_trigger_control", "查询全部或指定插件状态，或以 plugin_id 和 trigger_id/hook_id 启停、调参、真实执行。run_now 可通知或唤醒 Agent。",
             #"{"type":"object","properties":{"plugin_id":{"type":"string"},"trigger_id":{"type":"string"},"hook_id":{"type":"string"},"action":{"type":"string","enum":["status","enable","disable","update","run_now"]},"missed_policy":{"type":"string","enum":["coalesce","skip"]},"interval_minutes":{"type":"integer"},"cron":{"type":"string"},"cooldown_minutes":{"type":"integer"},"quiet_hours":{"type":"object","properties":{"start":{"type":"string"},"end":{"type":"string"}}}},"required":["action"]}"#, "sideEffect"),
            ("plugin_test", "在 workspace_directory 测试候选插件。传 tool 和 inputs 或 trigger_id/hook_event，事件使用隔离 KV，不实际唤醒。",
             #"{"type":"object","properties":{"workspace_directory":{"type":"string"},"tool":{"type":"string"},"inputs":{"type":"object"},"input":{"type":"object"},"expected_result":{},"trigger_id":{"type":"string"},"hook_event":{"type":"string","enum":["after_turn","on_foreground","conversation.archived","voice_call.ended"]},"hook_id":{"type":"string"},"mock_context":{"type":"object"}},"required":["workspace_directory"]}"#, "sideEffect")
        ]
        let legacy = toolNames.subtracting(native.map { $0.0 })
        return ToolKt.iosToolDeclarations(names: legacy.sorted()) + native.map { name, description, schema, effect in
            IosToolExposureBridgeKt.createDynamicWorkflowToolDeclaration(
                toolId: name, version: "1", description: description, inputsJson: schema, effectClass: effect
            )
        }
    }

    /// Keep the frozen catalog, replacing KMP's older plugin_test schema by name.
    @MainActor static func backgroundDeclarations(names: [String]) -> [Tool] {
        let others = ToolKt.iosToolDeclarations(names: names.filter { !toolNames.contains($0) })
        return others + declarations.filter { names.contains($0.name) }
    }

    static func isEventTest(_ args: [String: Any]) -> Bool {
        args["trigger_id"] != nil || args["hook_event"] != nil
    }
}

extension IOSPluginEventState {
    func statusJSON() throws -> [String: Any] {
        var object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(self)) as? [String: Any] ?? [:]
        object.removeValue(forKey: "revision")
        object.removeValue(forKey: "lastTurnId")
        object.removeValue(forKey: "lastDedupeKey")
        object[event == nil ? "trigger_id" : "hook_id"] = id
        if event == nil { object["missedPolicy"] = missedPolicy ?? "coalesce" }
        return object
    }

    func change(_ action: String, args: [String: Any], store: IOSPluginFileStore) throws -> Self {
        let package = try store.readLivePlugin(id: pluginId)
        guard hash == package.hash, let original = package.manifest.events.first(where: { $0.id == id }) else {
            throw IOSPluginFileStoreError.baseChanged
        }
        var updated = self
        switch action {
        case "enable", "disable":
            updated.enabled = action == "enable"
        case "update":
            guard ["missed_policy", "interval_minutes", "cron", "cooldown_minutes", "quiet_hours"].contains(where: { args[$0] != nil }) else {
                throw IOSPluginToolError.missingArgument("missed_policy, interval_minutes, cron, cooldown_minutes or quiet_hours")
            }
            func decode<T: Decodable>(_ key: String, _ type: T.Type) throws -> T {
                do {
                    let data = try JSONSerialization.data(withJSONObject: args[key] ?? NSNull(), options: [.fragmentsAllowed])
                    return try JSONDecoder().decode(type, from: data)
                } catch { throw IOSWakeError.invalid("\(key) 格式无效") }
            }
            if args["missed_policy"] != nil { updated.missedPolicy = try decode("missed_policy", String.self) }
            if args["interval_minutes"] != nil { updated.intervalMinutes = try decode("interval_minutes", Int.self) }
            if args["cron"] != nil { updated.cron = try decode("cron", String.self) }
            if args["cooldown_minutes"] != nil { updated.cooldownMinutes = try decode("cooldown_minutes", Int.self) }
            if let quiet = args["quiet_hours"] {
                updated.quietHours = quiet is NSNull ? nil : try decode("quiet_hours", IOSPluginQuietHours.self)
            }
            let errors = updated.effective(original).issues(path: id, hook: event != nil)
            if !errors.isEmpty { throw IOSPluginFileStoreError.validationFailed(errors) }
        default: throw IOSWakeError.invalid("action 无效")
        }
        updated.resetSchedule(at: Date())
        try store.saveEvent(updated, replacing: self)
        return updated
    }
}

extension IOSPluginToolService {
    func readPlugin(_ args: [String: Any]) throws -> String {
        guard let id = args["plugin_id"] as? String else { throw IOSPluginToolError.missingArgument("plugin_id") }
        let package = try pluginStore.readLivePlugin(id: id)
        var files: [String: String] = [:]
        for (path, data) in package.files where path == "plugin.json" || path.hasSuffix(".js") {
            let text = String(decoding: data, as: UTF8.self)
            files[path] = IOSCredentialRedactor.redactCredentials(path == "plugin.json" ? IOSCredentialRedactor.redact(text) : text)
        }
        let states = try pluginStore.eventStates(includeDisabled: true).filter { $0.pluginId == id }
        return IOSWorkspaceStore.json([
            "ok": true, "plugin_id": id, "hash": package.hash, "files": files,
            "historyRead": package.manifest.capabilities.historyRead,
            "historyAuthorized": pluginStore.hasHistoryGrant(id: id, hash: package.hash),
            "enabled": pluginStore.isPluginEnabled(id: id), "events": try states.map { try $0.statusJSON() }
        ])
    }

    func control(_ args: [String: Any]) async throws -> String {
        let action = args["action"] as? String ?? "status"
        let id = args["plugin_id"] as? String
        let trigger = args["trigger_id"] as? String
        let hook = args["hook_id"] as? String
        let matches = try pluginStore.eventStates(includeDisabled: true).filter {
            (id == nil || $0.pluginId == id) && (trigger == nil || ($0.event == nil && trigger == $0.id))
                && (hook == nil || ($0.event != nil && hook == $0.id))
        }
        if action == "status" {
            let statuses = try matches.map { event in
                var status = try event.statusJSON()
                status["historyAuthorized"] = pluginStore.hasHistoryGrant(id: event.pluginId, hash: event.hash)
                return status
            }
            return IOSWorkspaceStore.json(["ok": true, "events": statuses])
        }
        guard id != nil, (trigger == nil) != (hook == nil), let state = matches.first else {
            throw IOSWakeError.invalid("请指定有效的 plugin_id 和 trigger_id 或 hook_id")
        }
        let updated: IOSPluginEventState
        if action == "run_now" {
            updated = try await IOSPluginEventRunner.run(state, store: pluginStore, now: Date(), manual: true, historyStore: historyStore?()) { wake, name in
                try await IOSWakeScheduler.shared.deliverPluginWake(wake, name: name, state: state)
            }
            if pluginStore.baseDirectory.standardizedFileURL == URL.documentsDirectory.standardizedFileURL {
                await IOSWakeScheduler.shared.refreshScheduling()
            }
        } else {
            updated = try state.change(action, args: args, store: pluginStore)
        }
        var object = try updated.statusJSON()
        object["ok"] = action != "run_now" || updated.lastResult != "failed"
        return IOSWorkspaceStore.json(object)
    }

    func testEvent(_ args: [String: Any], package: IOSPluginPackage, approvedCandidate: Bool = false) async throws -> String {
        let trigger = args["trigger_id"] as? String
        let hook = args["hook_event"] as? String
        let hookId = args["hook_id"] as? String
        guard args["tool"] == nil, (trigger == nil) != (hook == nil),
              let item = package.manifest.events.first(where: {
                  if let trigger { return $0.event == nil && $0.id == trigger }
                  return $0.event == hook && (hookId == nil || hookId == $0.id)
              }) else { throw IOSWakeError.invalid("请指定一个有效的 trigger_id 或 hook_event") }
        let mock = args["mock_context"] as? [String: Any] ?? [:]
        let firedAt = mock["firedAtMs"] as? Int64 ?? Date().pluginMs
        guard (0...253402300799999).contains(firedAt) else { throw IOSWakeError.invalid("mock_context.firedAtMs 无效") }
        let date = Date(timeIntervalSince1970: Double(firedAt) / 1000)
        let turn = (mock["turn"] as? [String: Any]).map {
            IOSPluginTurn(turnId: IOSCredentialRedactor.redactCredentials($0["turnId"] as? String ?? "mock"),
                          toolCallCount: $0["toolCallCount"] as? Int ?? 0, hadError: $0["hadError"] as? Bool ?? false)
        }
        let started = Date()
        var result: [String: Any] = [
            "dryRun": true, "candidate_hash": package.hash, "storage": "isolated", "logs": [],
            "wakeDecision": ["wake": false], "wouldSuppressReason": NSNull(), "rawResult": NSNull()
        ]
        do {
            let history = IOSPluginHistory(store: historyStore?(), directory: pluginStore.baseDirectory,
                                           pluginId: package.manifest.id, hash: package.hash,
                                           capabilities: package.manifest.capabilities, approvedCandidate: approvedCandidate)
            let output = try await IOSPluginEventRunner.evaluate(
                package: package, item: item, directory: pluginStore.baseDirectory, date: date, dryRun: true, turn: turn,
                history: history, metadata: mock
            )
            result["ok"] = true
            result["rawResult"] = output.value
            result["logs"] = output.logs
            if let wake = try IOSPluginWake(output.value, configured: item.subagent) {
                let previous = try pluginStore.eventStates(includeDisabled: true).first {
                    $0.pluginId == package.manifest.id && $0.id == item.id
                }
                let state = IOSPluginEventState(pluginId: package.manifest.id, hash: package.hash, item: item, now: date, previous: previous)
                var decision: [String: Any] = [
                    "wake": true, "mode": wake.mode, "summary": wake.summary, "urgency": wake.urgency,
                    "payload": try JSONSerialization.jsonObject(with: Data(wake.payload.utf8), options: .fragmentsAllowed),
                    "dedupeKey": wake.dedupeKey as Any? ?? NSNull()
                ] as [String: Any]
                if let spec = wake.subagent {
                    decision["subagent"] = spec.preview(historyRead: package.manifest.capabilities.historyRead)
                }
                result["wakeDecision"] = decision
                result["wouldSuppressReason"] = wake.suppression(state, now: date, scheduled: mock["scheduled"] as? Bool == true) as Any? ?? NSNull()
            }
        } catch {
            result["ok"] = false
            result["error"] = IOSCredentialRedactor.redactCredentials(error.localizedDescription)
        }
        result["durationMs"] = Date().pluginMs - started.pluginMs
        return IOSWorkspaceStore.json(result)
    }
}
