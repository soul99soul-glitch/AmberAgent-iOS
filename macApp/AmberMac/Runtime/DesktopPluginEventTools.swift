import Foundation

extension DesktopPluginStore {
    private func eventStatus(_ plugin: DesktopInstalledPlugin, _ original: DesktopPluginEvent) -> [String: Any] {
        let key = plugin.id + ":" + original.id
        let state = eventStates[key] ?? .init()
        let item = state.effective(original)
        func ms(_ date: Date?) -> Any {
            guard let date else { return NSNull() }
            return Int64(date.timeIntervalSince1970 * 1000)
        }
        var value: [String: Any] = [
            "historyRead": historyEnabled(plugin), "historyReadApproved": historyApproved(plugin),
            "plugin_id": plugin.id, "pluginEnabled": plugin.enabled, "enabled": item.enabled == true,
            "running": runningEvents.contains(key), "lastRunAtMs": ms(state.lastRun), "nextRunAtMs": ms(state.nextRun),
            "lastWakeAtMs": ms(state.lastWake), "consecutiveFailures": state.failures, "retryAtMs": ms(state.retryAt),
            "lastResult": state.lastResult as Any? ?? NSNull(), "reason": state.reason as Any? ?? NSNull(),
            "cooldownMinutes": item.cooldownMinutes ?? 15, "timeoutMs": item.timeout
        ]
        if let spec = state.subagentOverride ?? item.subagent {
            value["subagent"] = ["role": spec.role ?? "", "instructions": IOSCredentialRedactor.redactCredentials(spec.instructions),
                                 "maxTurns": spec.maxTurns ?? 6,
                                 "allowedTools": (try? spec.resolved(history: historyEnabled(plugin)).allowedTools) ?? []] as [String: Any]
        }
        if let event = item.event {
            value["hook_id"] = item.id
            value["event"] = event
        } else {
            value["trigger_id"] = item.id
            value["kind"] = item.kind
            value["missedPolicy"] = item.missedPolicy ?? "coalesce"
            if let cron = item.cron { value["cron"] = cron } else { value["intervalMinutes"] = item.intervalMinutes ?? 30 }
        }
        if let hours = item.quietHours { value["quietHours"] = ["start": hours.start, "end": hours.end] }
        return value
    }

    func executePluginRead(argumentsJSON: String) throws -> String {
        let args = try JSONSerialization.jsonObject(with: Data(argumentsJSON.utf8)) as? [String: Any]
        guard let id = args?["plugin_id"] as? String, let plugin = plugins.first(where: { $0.id == id }) else {
            throw DesktopRuntimeError.message("plugin_id 找不到已安装插件")
        }
        let manifest = plugin.manifest
        // Project package assets only. Never serialize the settings cache, Keychain or storage.json.
        var json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(manifest)) as? [String: Any] ?? [:]
        if var fields = json["settings_schema"] as? [[String: Any]] {
            for i in fields.indices where fields[i]["kind"] as? String == "secret" {
                fields[i].removeValue(forKey: "defaultValue")
                fields[i].removeValue(forKey: "placeholder")
            }
            json["settings_schema"] = fields
        }
        var files = [String: String]()
        if !plugin.isBuiltIn {
            let folder = directory.appendingPathComponent(id)
            var paths = Set(manifest.tools.compactMap(\.scriptPath) + manifest.events.compactMap(\.entry))
            if FileManager.default.fileExists(atPath: folder.appendingPathComponent(manifest.main).path),
               manifest.main.hasSuffix(".js") { paths.insert(manifest.main) }
            if manifest.events.contains(where: { item in
                item.entry == nil && !manifest.tools.contains { $0.name == item.handler }
            }) { paths.insert("index.js") }
            for path in paths where path.hasSuffix(".js") {
                files[path] = IOSCredentialRedactor.redactCredentials(try Self.readPluginScript(path, in: folder))
            }
        }
        let safeManifest = IOSCredentialRedactor.redact(try Self.encodeJSONObject(json))
        return try Self.encodeJSONObject([
            "ok": true, "id": id, "plugin.json": try JSONSerialization.jsonObject(with: Data(safeManifest.utf8)),
            "historyRead": historyEnabled(plugin), "historyReadApproved": historyApproved(plugin),
            "files": files, "package_hash": plugin.packageHash, "builtIn": plugin.isBuiltIn,
            "triggers": manifest.triggers.map { eventStatus(plugin, $0) },
            "hooks": manifest.hooks.map { eventStatus(plugin, $0) }
        ])
    }

    func setEventEnabled(_ plugin: DesktopInstalledPlugin, _ entry: DesktopPluginEvent, enabled: Bool) {
        let key = plugin.id + ":" + entry.id
        var state = eventStates[key] ?? .init()
        state.enabled = enabled
        if enabled { state.resetFailures() }
        applyEventState(state, plugin: plugin, entry: entry)
    }

    private func applyEventState(_ state: DesktopPluginEventState, plugin: DesktopInstalledPlugin, entry: DesktopPluginEvent) {
        var next = state
        next.reschedule(state.effective(entry), now: eventScheduler?.pluginNow ?? referenceDateProvider(),
                        calendar: eventScheduler?.pluginCalendar ?? .current)
        if !plugin.enabled { next.nextRun = nil }
        eventRevisions[plugin.id + ":" + entry.id, default: 0] += 1
        eventStates[plugin.id + ":" + entry.id] = next
        saveEventStates()
    }

    func executePluginTriggerControl(argumentsJSON: String) async throws -> String {
        guard let args = try JSONSerialization.jsonObject(with: Data(argumentsJSON.utf8)) as? [String: Any],
              let action = args["action"] as? String else { throw DesktopRuntimeError.message("缺少 action") }
        let id = args["plugin_id"] as? String
        let trigger = args["trigger_id"] as? String, hook = args["hook_id"] as? String
        guard trigger == nil || hook == nil else { throw DesktopRuntimeError.message("trigger_id 与 hook_id 只能指定一项") }
        let matches = plugins.filter { id == nil || $0.id == id }.flatMap { plugin in
            plugin.manifest.events.filter { entry in
                if let trigger { return entry.event == nil && entry.id == trigger }
                if let hook { return entry.event != nil && entry.id == hook }
                return true
            }.map { (plugin, $0) }
        }
        if action == "update", let value = args["history_read"] {
            guard let id, let plugin = plugins.first(where: { $0.id == id }), let flag = value as? NSNumber,
                  CFGetTypeID(flag) == CFBooleanGetTypeID(), args.count == 3 else {
                throw DesktopRuntimeError.message("history_read 只接受 plugin_id、action 和布尔开关")
            }
            try setHistoryEnabled(plugin, enabled: flag.boolValue)
        } else if action != "status" {
            guard id != nil, trigger != nil || hook != nil, matches.count == 1, let (plugin, entry) = matches.first else {
                throw DesktopRuntimeError.message("请指定已安装的 plugin_id 与 trigger_id 或 hook_id")
            }
            let key = plugin.id + ":" + entry.id
            var state = eventStates[key] ?? .init()
            switch action {
            case "enable", "disable":
                setEventEnabled(plugin, entry, enabled: action == "enable")
            case "update":
                func integer(_ name: String) throws -> Int? {
                    guard let value = args[name] else { return nil }
                    guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(), let i = value as? Int
                    else { throw DesktopRuntimeError.message("\(name) 须为整数") }
                    return i
                }
                if args["interval_minutes"] != nil && args["cron"] != nil { throw DesktopRuntimeError.message("interval_minutes 与 cron 不能混用") }
                if let raw = args["subagent"] {
                    if raw is NSNull {
                        state.subagentOverride = nil
                    } else {
                        let data = try JSONSerialization.data(withJSONObject: raw, options: .fragmentsAllowed)
                        guard let spec = try? JSONDecoder().decode(DesktopPluginSubagent.self, from: data) else {
                            throw DesktopRuntimeError.message("subagent 需要 instructions 与有效参数")
                        }
                        try spec.validate(path: "subagent")
                        state.subagentOverride = spec
                    }
                }
                if let value = args["missed_policy"] {
                    guard let policy = value as? String else { throw DesktopRuntimeError.message("missed_policy 须为字符串") }
                    state.missedPolicy = policy
                }
                if let interval = try integer("interval_minutes") { state.intervalMinutes = interval; state.cron = nil }
                if let cron = args["cron"] {
                    guard let rule = cron as? String else { throw DesktopRuntimeError.message("cron 须为字符串") }
                    state.cron = rule
                    state.intervalMinutes = nil
                }
                if let cooldown = try integer("cooldown_minutes") { state.cooldownMinutes = cooldown }
                if let hours = args["quiet_hours"] {
                    guard let pair = hours as? [String: String], let start = pair["start"], let end = pair["end"]
                    else { throw DesktopRuntimeError.message("quiet_hours 需要 start 和 end") }
                    state.quietHours = .init(start: start, end: end)
                }
                try state.effective(entry).validate(path: key, hook: hook != nil)
                applyEventState(state, plugin: plugin, entry: entry)
            case "run_now":
                guard plugin.enabled, state.effective(entry).enabled == true else { throw DesktopRuntimeError.message("请先启用插件与该事件") }
                if let scheduler = eventScheduler {
                    guard let task = scheduler.startEvent(key, manual: true) else {
                        throw DesktopRuntimeError.message("调度已暂停、事件正在运行或并发槽已满")
                    }
                    await task.value
                } else { try await runEvent(key, manual: true) }
            default: throw DesktopRuntimeError.message("不支持的 action")
            }
        }
        let rows = matches.map { eventStatus($0.0, $0.1) }
        let failed = action == "run_now" && rows.first?["lastResult"] as? String == "failed"
        var result: [String: Any] = ["ok": !failed, "events": rows, "paused": eventScheduler?.isPaused ?? false]
        if let plugin = plugins.first(where: { $0.id == id }) {
            result["historyRead"] = historyEnabled(plugin)
            result["historyReadApproved"] = historyApproved(plugin)
        }
        return try Self.encodeJSONObject(result)
    }
}
