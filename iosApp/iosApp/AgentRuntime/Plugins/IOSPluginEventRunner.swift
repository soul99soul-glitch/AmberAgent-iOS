import Foundation

struct IOSPluginTurn: Codable, Sendable {
    let turnId: String
    let toolCallCount: Int
    let hadError: Bool
}

struct IOSPluginWake {
    let mode: String
    let summary: String
    let payload: String
    let urgency: String
    let dedupeKey: String?

    let subagent: IOSPluginSubagent?

    init?(_ value: Any, configured: IOSPluginSubagent? = nil) throws {
        guard let object = value as? [String: Any], let flag = object["wake"] as? NSNumber,
              CFGetTypeID(flag) == CFBooleanGetTypeID(), flag.boolValue else { return nil }
        if object["mode"] != nil && !(object["mode"] is String) { throw IOSWakeError.invalid("wake.mode 无效") }
        mode = object["mode"] as? String ?? "agent"
        urgency = object["urgency"] as? String ?? "normal"
        guard ["agent", "feed", "notify", "subagent"].contains(mode), ["low", "normal", "high"].contains(urgency) else {
            throw IOSWakeError.invalid("wake.mode 或 urgency 无效")
        }
        if mode == "subagent" {
            let spec: IOSPluginSubagent
            if let raw = object["subagent"] {
                do {
                    spec = try JSONDecoder().decode(IOSPluginSubagent.self, from: JSONSerialization.data(withJSONObject: raw, options: .fragmentsAllowed))
                } catch { throw IOSWakeError.invalid("wake.subagent 需要有效的 instructions、allowedTools 和 maxTurns") }
            } else if let configured { spec = configured }
            else { throw IOSWakeError.invalid("wake.subagent.instructions 缺失") }
            let issues = spec.issues(path: "wake.subagent")
            guard issues.isEmpty else { throw IOSPluginFileStoreError.validationFailed(issues) }
            subagent = spec
        } else { subagent = nil }
        let text = IOSCredentialRedactor.redactCredentials(object["summary"] as? String ?? "")
        summary = String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(240))
        dedupeKey = (object["dedupeKey"] as? String).map { String(IOSCredentialRedactor.redactCredentials($0).prefix(256)) }
        let data = try JSONSerialization.data(withJSONObject: object["payload"] ?? [:], options: [.sortedKeys, .fragmentsAllowed])
        let safe = IOSCredentialRedactor.redactCredentials(IOSCredentialRedactor.redact(String(decoding: data, as: UTF8.self)))
        payload = safe.utf8.count <= 4096 ? safe : "{}"
    }

    func suppression(_ state: IOSPluginEventState, now: Date, scheduled: Bool) -> String? {
        if (mode == "agent" || mode == "subagent") && scheduled && state.event == "after_turn" { return "suppressed_recursion" }
        if urgency != "high", state.quietHours?.contains(now) == true { return "suppressed_quiet_hours" }
        if let last = state.lastWakeAtMs, Double(now.pluginMs - last) < Double(state.cooldownMinutes) * 60_000 {
            return dedupeKey != nil && dedupeKey == state.lastDedupeKey ? "suppressed_dedupe" : "suppressed_cooldown"
        }
        return nil
    }
}

@MainActor
enum IOSPluginEventRunner {
    private static var running = Set<String>()

    static func evaluate(
        package: IOSPluginPackage, item: IOSPluginEvent, directory: URL, date: Date,
        dryRun: Bool, turn: IOSPluginTurn?, history: IOSPluginHistory? = nil,
        metadata: [String: Any] = [:]
    ) async throws -> (value: Any, logs: [String]) {
        guard let file = item.scriptPath(package.manifest.tools), let bytes = package.files[file] else {
            throw IOSPluginFileStoreError.missing
        }
        let source = String(decoding: bytes, as: UTF8.self)
        let body = file == "index.js" ? item.body(source) : source
        let input = try JSONEncoder().encode(item.input ?? [:])
        let literal = try JSONEncoder().encode(String(decoding: input, as: UTF8.self))
        let code = """
        (function(input, context) {
          'use strict';
          \(body)
        })(JSON.parse(\(String(decoding: literal, as: UTF8.self))), host.eventContext())
        """
        let pluginId = package.manifest.id
        let deadline = Date(timeIntervalSinceNow: Double(item.timeout) / 1000)
        let calls = IOSPluginHostCallState()
        let domains = package.manifest.capabilities.networkDomains
        let observations = IOSAgentObservabilityStore.shared
        let runId = dryRun ? "" : turn?.turnId ?? ""
        let catalog = ChatPluginExecution.hostCatalogJSON(bridge: nil, fallbackTools: ChatStaticToolDeclarationCache.baseBlock1Tools)
        var bridge = IOSJsSandboxPluginBridge(
            kvStore: dryRun ? IOSPluginKVStore() : IOSPluginKVStore(baseDirectory: directory, pluginId: pluginId),
            httpFetch: { url, options in
                await ChatPluginExecution.performPluginHTTPFetch(
                    rawURL: url, optionsJSON: options, allowedDomains: domains, scriptDeadline: deadline,
                    transport: nil, hostCallState: calls
                )
            },
            catalogJSON: catalog,
            pluginsProvider: { IOSAgentObservabilityStore.pluginsJSON(from: IOSPluginFileStore(baseDirectory: directory)) },
            executionHistoryProvider: { scope, limit in
                scope == "current_task" && !runId.isEmpty ? observations.executionHistoryJSON(runId: runId, limit: limit) : "[]"
            },
            metricsProvider: { observations.metricsJSON(runId: runId, scope: $0, sinceMs: $1) },
            eventsProvider: { observations.eventsJSON(limit: $0, kind: $1, sinceMs: $2) },
            deadline: deadline
        )
        bridge.history = history
        var context: [String: Any] = [
            "source": dryRun ? "dry_run" : (item.event == nil ? "trigger" : "hook"),
            "firedAtMs": date.pluginMs, "triggerId": item.event == nil ? item.id as Any : NSNull(),
            "hookEvent": item.event as Any? ?? NSNull()
        ]
        if let turn, item.event == "after_turn" {
            context["turn"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(turn))
        }
        switch item.event {
        case "conversation.archived":
            context["conversationId"] = (metadata["conversationId"] as? String).map(IOSCredentialRedactor.redactCredentials)
            context["episodeId"] = (metadata["episodeId"] as? String).map(IOSCredentialRedactor.redactCredentials)
            context["messageCount"] = metadata["messageCount"] as? Int ?? 0
        case "voice_call.ended":
            context["callId"] = (metadata["callId"] as? String).map(IOSCredentialRedactor.redactCredentials)
            context["durationSec"] = metadata["durationSec"] as? Int ?? 0
            context["turnCount"] = metadata["turnCount"] as? Int ?? 0
        case nil:
            context["scheduledForMs"] = metadata["scheduledForMs"] as? Int64 ?? date.pluginMs
            context["missedCount"] = max(1, metadata["missedCount"] as? Int ?? 1)
        default: break
        }
        bridge.eventContextJSON = IOSWorkspaceStore.json(context)
        let declared = package.manifest.tools.first { $0.name == item.handler }?.hostTools ?? []
        let tools = IOSJsSandboxTools(availableToolNames: Array(declared), hostCall: { name, _ in
            if name == "tools_list" { return catalog }
            calls.fail("background_approval_denied")
            return #"{"ok":false,"error":"background_approval_denied"}"#
        })
        let result = await IOSJsSandboxEngine().evaluate(
            code: code, timeoutMs: item.timeout, maxOutputChars: 32_000,
            tools: tools, pluginBridge: bridge, restrictedPluginMode: true
        )
        if let failure = calls.snapshot().failure {
            throw IOSWakeError.invalid(failure.reason == "background_approval_denied" ? failure.reason : "http_error")
        }
        switch result {
        case .success(let json, let logs):
            return (try JSONSerialization.jsonObject(with: Data(json.utf8), options: [.fragmentsAllowed]), logs)
        // A live exception can contain storage values or HTTP response text. Only candidate tests echo details.
        case .failure(let message): throw IOSWakeError.invalid(dryRun ? message : "script_error")
        case .timedOut: throw IOSWakeError.invalid("timeout")
        }
    }

    static func run(
        _ state: IOSPluginEventState, store: IOSPluginFileStore, now: Date,
        turn: IOSPluginTurn? = nil, scheduled: Bool = false, manual: Bool = false,
        historyStore: IOSConversationStore? = nil, metadata: [String: Any] = [:],
        deliver: (IOSPluginWake, String) async throws -> Void
    ) async throws -> IOSPluginEventState {
        let key = "\(store.baseDirectory.path)/\(state.pluginId)/\(state.id)"
        guard running.insert(key).inserted else { throw IOSWakeError.invalid("already_running") }
        defer { running.remove(key) }
        guard state.enabled, try store.eventStates().contains(state) else { throw IOSWakeError.invalid("disabled_or_changed") }
        if !manual {
            if let until = state.backoffUntilMs, until > now.pluginMs { return state }
            if state.event == "on_foreground", let last = state.lastRunAtMs, now.pluginMs - last < 60_000 { return state }
            if let turn, state.lastTurnId == turn.turnId { return state }
        }
        let directory = store.baseDirectory
        var updated = state
        updated.lastTurnId = turn?.turnId
        var context = metadata
        if !manual, let slots = state.dueSlots(at: now) {
            if state.missedPolicy == "skip", slots.count > 1 || now.pluginMs - slots.scheduled > 120_000 {
                updated.nextRunAtMs = slots.future
                updated.lastResult = "suppressed"
                updated.reason = "suppressed_missed"
                try store.saveEvent(updated, replacing: state)
                return updated
            }
            context["scheduledForMs"] = slots.scheduled
            context["missedCount"] = slots.count
        }
        do {
            let package = try await Task.detached {
                try IOSPluginFileStore(baseDirectory: directory).readLivePlugin(id: state.pluginId)
            }.value
            guard package.hash == state.hash,
                  let item = package.manifest.events.first(where: { $0.id == state.id }),
                  try store.eventStates().contains(state) else { throw IOSPluginFileStoreError.baseChanged }
            try Task.checkCancellation()
            let history = IOSPluginHistory(store: historyStore, directory: directory, pluginId: state.pluginId,
                                           hash: state.hash, capabilities: package.manifest.capabilities)
            let output = try await evaluate(package: package, item: item, directory: directory, date: now,
                                            dryRun: false, turn: turn, history: history, metadata: context)
            try Task.checkCancellation()
            if let wake = try IOSPluginWake(output.value, configured: item.subagent) {
                if let reason = wake.suppression(state, now: now, scheduled: scheduled) {
                    updated.finish("suppressed", reason: reason, at: now)
                } else {
                    guard try store.eventStates().contains(state) else { throw IOSPluginFileStoreError.baseChanged }
                    try await deliver(wake, package.manifest.name)
                    updated.lastWakeAtMs = now.pluginMs
                    updated.lastDedupeKey = wake.dedupeKey
                    updated.finish("woke", reason: wake.mode, at: now)
                }
            } else {
                updated.finish("silent", reason: nil, at: now)
            }
        } catch {
            // A hot replacement owns its new schedule. Only advance the failed snapshot if still live.
            guard try store.eventStates().contains(state) else { throw IOSPluginFileStoreError.baseChanged }
            let reason = IOSCredentialRedactor.redactCredentials(error.localizedDescription)
            updated.finish("failed", reason: String(reason.prefix(240)), at: now)
        }
        try store.saveEvent(updated, replacing: state)
        return updated
    }
}
