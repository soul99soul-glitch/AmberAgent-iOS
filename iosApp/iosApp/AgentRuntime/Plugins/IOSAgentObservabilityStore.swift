import Foundation

enum IOSObservabilityExecutionStatus: String, Sendable, Equatable {
    case succeeded
    case failed
    case denied
    case cancelled
    case pending
}

enum IOSObservabilityVerificationStatus: String, Sendable, Equatable {
    case unverified
    case verified
    case verificationFailed = "verification_failed"
    case notApplicable = "not_applicable"
}

enum IOSObservabilityEventKind: String, Sendable, Equatable, CaseIterable {
    case approval
    case plugin
    case mcp
    case crossDevice = "cross_device"
    case lifecycle
}

/// Privacy-sanitized execution metadata returned by `host.executionHistory()`.
/// Strictly limited to the 8 contract fields — never holds raw args, output, secrets, or target keys.
struct IOSObservabilityExecutionEntry: Sendable, Equatable {
    let callId: String
    let toolName: String
    let sequence: Int
    let status: IOSObservabilityExecutionStatus
    let durationMs: Int
    let errorCode: String?
    let verificationStatus: IOSObservabilityVerificationStatus
    let verificationOf: String?

    var jsonObject: [String: Any] {
        [
            "callId": callId,
            "toolName": toolName,
            "sequence": sequence,
            "status": status.rawValue,
            "durationMs": max(0, durationMs),
            "errorCode": errorCode as Any? ?? NSNull(),
            "verificationStatus": verificationStatus.rawValue,
            "verificationOf": verificationOf as Any? ?? NSNull(),
        ]
    }
}

/// Privacy-sanitized lifecycle event returned by `host.events()`.
struct IOSObservabilityEventEntry: Sendable, Equatable {
    let ts: Int64
    let kind: IOSObservabilityEventKind
    let target: String
    let outcome: String
    let code: String?

    var jsonObject: [String: Any] {
        [
            "ts": ts,
            "kind": kind.rawValue,
            "target": target,
            "outcome": outcome,
            "code": code as Any? ?? NSNull(),
        ]
    }
}

/// Bounded in-memory self-observability ring store backing `host.executionHistory`,
/// `host.metrics`, and `host.events`. Strictly read-only from JS and sanitized by construction.
final class IOSAgentObservabilityStore: @unchecked Sendable {
    static let shared = IOSAgentObservabilityStore()

    static let maxRollingExecutions = 300
    static let maxPerRunExecutions = 300
    static let maxRetainedRuns = 16
    static let maxEvents = 150

    private enum TargetKey: Equatable, Hashable, Sendable {
        case workspacePath(String)
        case pluginId(String)
        case pluginWorkspaceDir(String)
        case phoneUI(String?)
    }

    private enum TargetRole: Sendable {
        case workspaceMutating
        case workspaceReadExact
        case workspaceReadScope
        case pluginImport
        case pluginMutating
        case pluginValidate
        case pluginTest
        case pluginList
        case pluginInvocation(String, isReadOnly: Bool)
        case phoneMutating
        case phoneObserve
        case readOnly
        case mutating
    }

    private struct StoredExecution: Sendable {
        let runId: String
        let timestampMs: Int64
        var entry: IOSObservabilityExecutionEntry
        let role: TargetRole
        let targetKeys: [TargetKey]
    }

    private let lock = NSLock()
    private var rollingExecutions: [StoredExecution] = []
    private var runExecutions: [String: [StoredExecution]] = [:]
    private var runSequences: [String: Int] = [:]
    private var runOrder: [String] = []
    private var events: [IOSObservabilityEventEntry] = []

    init() {}

    /// Clears all buffered metadata (tests only).
    func reset() {
        lock.withLock {
            rollingExecutions.removeAll()
            runExecutions.removeAll()
            runSequences.removeAll()
            runOrder.removeAll()
            events.removeAll()
        }
    }

    // MARK: - Recording

    /// Records one tool call's sanitized metadata. Raw `argumentsJSON` and `outputText`
    /// are inspected ONLY to derive non-exposed internal target keys (e.g. normalized path / plugin id)
    /// and a short error code; they are NEVER retained or exposed.
    func recordExecution(
        runId: String,
        callId: String,
        toolName: String,
        argumentsJSON: String,
        outputText: String? = nil,
        status: IOSObservabilityExecutionStatus,
        durationMs: Int,
        errorCode: String? = nil,
        isReadOnlyOverride: Bool? = nil,
        timestampMs: Int64 = IOSAgentObservabilityStore.nowMs()
    ) {
        let normalizedRunId = runId.trimmingCharacters(in: .whitespacesAndNewlines)
        let safeCallId = callId.isEmpty ? UUID().uuidString : callId
        let safeToolName = Self.sanitizeIdentifier(toolName, fallback: "unknown_tool")
        let safeDuration = max(0, durationMs)
        let safeErrorCode = status == .succeeded ? nil : Self.sanitizeCode(errorCode)
        let args = Self.parseJSONObject(argumentsJSON)
        let output = outputText.flatMap(Self.parseJSONObject)
        let role = Self.classifyRole(
            toolName: safeToolName,
            args: args,
            isReadOnlyOverride: isReadOnlyOverride
        )
        let targetKeys = Self.extractTargetKeys(
            role: role,
            toolName: safeToolName,
            args: args,
            output: output
        )
        let initialVerification: IOSObservabilityVerificationStatus = Self.isDefaultNotApplicable(role)
            ? .notApplicable
            : .unverified

        lock.withLock {
            // If this exact (runId, callId) was already recorded, update it in place to prevent duplicates.
            if !normalizedRunId.isEmpty,
               var list = runExecutions[normalizedRunId],
               let existingIdx = list.lastIndex(where: { $0.entry.callId == safeCallId }) {
                let existing = list[existingIdx]
                let updated = IOSObservabilityExecutionEntry(
                    callId: existing.entry.callId,
                    toolName: safeToolName,
                    sequence: existing.entry.sequence,
                    status: status,
                    durationMs: safeDuration,
                    errorCode: safeErrorCode,
                    verificationStatus: existing.entry.verificationStatus,
                    verificationOf: existing.entry.verificationOf
                )
                list[existingIdx].entry = updated
                runExecutions[normalizedRunId] = list
                if let rollingIdx = rollingExecutions.lastIndex(where: {
                    $0.runId == normalizedRunId && $0.entry.callId == safeCallId
                }) {
                    rollingExecutions[rollingIdx].entry = updated
                }
                return
            }

            let sequence: Int
            if !normalizedRunId.isEmpty {
                let next = (runSequences[normalizedRunId] ?? 0) + 1
                runSequences[normalizedRunId] = next
                sequence = next
            } else {
                sequence = 1
            }

            var verificationOf: String? = nil
            if !normalizedRunId.isEmpty,
               (status == .succeeded || status == .failed),
               var list = runExecutions[normalizedRunId],
               let targetIdx = Self.findVerifiedTargetIndex(
                   forRole: role,
                   targetKeys: targetKeys,
                   in: list
               ) {
                let targetCallId = list[targetIdx].entry.callId
                verificationOf = targetCallId
                let updatedVerification: IOSObservabilityVerificationStatus =
                    status == .succeeded ? .verified : .verificationFailed
                let targetEntry = list[targetIdx].entry
                let patched = IOSObservabilityExecutionEntry(
                    callId: targetEntry.callId,
                    toolName: targetEntry.toolName,
                    sequence: targetEntry.sequence,
                    status: targetEntry.status,
                    durationMs: targetEntry.durationMs,
                    errorCode: targetEntry.errorCode,
                    verificationStatus: updatedVerification,
                    verificationOf: targetEntry.verificationOf
                )
                list[targetIdx].entry = patched
                runExecutions[normalizedRunId] = list
                if let rollingIdx = rollingExecutions.lastIndex(where: {
                    $0.runId == normalizedRunId && $0.entry.callId == targetCallId
                }) {
                    rollingExecutions[rollingIdx].entry = patched
                }
            }

            let entry = IOSObservabilityExecutionEntry(
                callId: safeCallId,
                toolName: safeToolName,
                sequence: sequence,
                status: status,
                durationMs: safeDuration,
                errorCode: safeErrorCode,
                verificationStatus: initialVerification,
                verificationOf: verificationOf
            )
            let stored = StoredExecution(
                runId: normalizedRunId,
                timestampMs: timestampMs,
                entry: entry,
                role: role,
                targetKeys: targetKeys
            )

            rollingExecutions.append(stored)
            if rollingExecutions.count > Self.maxRollingExecutions {
                rollingExecutions.removeFirst(rollingExecutions.count - Self.maxRollingExecutions)
            }

            if !normalizedRunId.isEmpty {
                if runExecutions[normalizedRunId] == nil {
                    runOrder.append(normalizedRunId)
                    if runOrder.count > Self.maxRetainedRuns {
                        let evicted = runOrder.removeFirst()
                        runExecutions.removeValue(forKey: evicted)
                        runSequences.removeValue(forKey: evicted)
                    }
                }
                var list = runExecutions[normalizedRunId] ?? []
                list.append(stored)
                if list.count > Self.maxPerRunExecutions {
                    list.removeFirst(list.count - Self.maxPerRunExecutions)
                }
                runExecutions[normalizedRunId] = list
            }
        }
    }

    /// Infers sanitized status and error code from a tool output payload without retaining the payload.
    static func inferOutcome(
        from outputText: String?,
        defaultStatus: IOSObservabilityExecutionStatus = .succeeded
    ) -> (status: IOSObservabilityExecutionStatus, errorCode: String?) {
        guard let outputText, let obj = parseJSONObject(outputText) else {
            return (defaultStatus, defaultStatus == .succeeded ? nil : defaultStatus.rawValue)
        }
        let rawStatus = (obj["status"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let denied = (obj["denied"] as? Bool) == true || rawStatus == "denied"
        if denied {
            let code = sanitizeCode(obj["policy"] as? String)
                ?? sanitizeCode(obj["error_code"] as? String)
                ?? sanitizeCode(obj["code"] as? String)
                ?? "denied"
            return (.denied, code)
        }
        if rawStatus == "cancelled" || rawStatus == "canceled" {
            return (.cancelled, "cancelled")
        }
        if rawStatus == "timeout" || rawStatus == "timed_out" {
            return (.failed, "timeout")
        }
        if rawStatus == "outcome_unknown" || rawStatus == "unknown_after_action" {
            return (.failed, "outcome_unknown")
        }
        if (obj["ok"] as? Bool) == false || rawStatus == "failed" || rawStatus == "test_failed" {
            let code = sanitizeCode(obj["error_code"] as? String)
                ?? sanitizeCode(obj["code"] as? String)
                ?? sanitizeCode(obj["error"] as? String)
                ?? sanitizeCode(rawStatus)
                ?? "failed"
            return (.failed, code)
        }
        return (defaultStatus, defaultStatus == .succeeded ? nil : defaultStatus.rawValue)
    }

    func recordEvent(
        kind: IOSObservabilityEventKind,
        target: String,
        outcome: String,
        code: String? = nil,
        ts: Int64 = IOSAgentObservabilityStore.nowMs()
    ) {
        let entry = IOSObservabilityEventEntry(
            ts: ts,
            kind: kind,
            target: Self.sanitizeTarget(target),
            outcome: Self.sanitizeCode(outcome) ?? "unknown",
            code: Self.sanitizeCode(code)
        )
        lock.withLock {
            events.append(entry)
            if events.count > Self.maxEvents {
                events.removeFirst(events.count - Self.maxEvents)
            }
        }
    }

    // MARK: - Queries (Read-only)

    /// Returns strictly current-task (`runId`) execution history ordered by ascending `sequence`.
    /// Never leaks cross-session / cross-run entries.
    func executionHistory(runId: String, limit: Int = 100) -> [IOSObservabilityExecutionEntry] {
        let normalizedRunId = runId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedRunId.isEmpty else { return [] }
        let clampedLimit = min(max(limit, 1), 200)
        return lock.withLock {
            let list = runExecutions[normalizedRunId] ?? []
            return list.suffix(clampedLimit).map(\.entry)
        }
    }

    func executionHistoryJSON(runId: String, limit: Int = 100) -> String {
        let entries = executionHistory(runId: runId, limit: limit).map(\.jsonObject)
        return Self.encodeJSON(entries, fallback: "[]")
    }

    func metricsJSON(
        runId: String,
        scope: String = "recent",
        sinceMs: Int64? = nil
    ) -> String {
        let normalizedScope = scope == "current_task" ? "current_task" : "recent"
        let normalizedRunId = runId.trimmingCharacters(in: .whitespacesAndNewlines)
        let records: [StoredExecution] = lock.withLock {
            let source: [StoredExecution]
            if normalizedScope == "current_task" {
                source = normalizedRunId.isEmpty ? [] : (runExecutions[normalizedRunId] ?? [])
            } else {
                source = rollingExecutions
            }
            if let sinceMs {
                return source.filter { $0.timestampMs >= sinceMs }
            }
            return source
        }

        let total = records.count
        var succeeded = 0
        var failed = 0
        var denied = 0
        var cancelled = 0
        var durations: [Int] = []
        durations.reserveCapacity(total)
        var byToolMap: [String: [StoredExecution]] = [:]

        for item in records {
            switch item.entry.status {
            case .succeeded: succeeded += 1
            case .failed: failed += 1
            case .denied: denied += 1
            case .cancelled: cancelled += 1
            case .pending: break
            }
            durations.append(max(0, item.entry.durationMs))
            byToolMap[item.entry.toolName, default: []].append(item)
        }

        let successRate = total > 0 ? Self.round4(Double(succeeded) / Double(total)) : 0.0
        let failureRate = total > 0 ? Self.round4(Double(failed) / Double(total)) : 0.0
        let avgDurationMs = Self.averageDuration(durations)
        let p95DurationMs = Self.p95Duration(durations)

        let byTool: [[String: Any]] = byToolMap.map { toolName, items in
            let toolCount = items.count
            let toolSucceeded = items.filter { $0.entry.status == .succeeded }.count
            let toolFailed = items.filter { $0.entry.status == .failed }.count
            let toolFailureRate = toolCount > 0 ? Self.round4(Double(toolFailed) / Double(toolCount)) : 0.0
            let toolDurations = items.map { max(0, $0.entry.durationMs) }
            var errorCounts: [String: Int] = [:]
            for item in items {
                if let code = item.entry.errorCode, !code.isEmpty {
                    errorCounts[code, default: 0] += 1
                }
            }
            let topErrorCode = errorCounts.sorted { lhs, rhs in
                if lhs.value != rhs.value { return lhs.value > rhs.value }
                return lhs.key < rhs.key
            }.first?.key

            return [
                "toolName": toolName,
                "count": toolCount,
                "succeeded": toolSucceeded,
                "failed": toolFailed,
                "failureRate": toolFailureRate,
                "avgDurationMs": Self.averageDuration(toolDurations),
                "p95DurationMs": Self.p95Duration(toolDurations),
                "topErrorCode": topErrorCode as Any? ?? NSNull(),
            ]
        }.sorted { lhs, rhs in
            let lc = lhs["count"] as? Int ?? 0
            let rc = rhs["count"] as? Int ?? 0
            if lc != rc { return lc > rc }
            return (lhs["toolName"] as? String ?? "") < (rhs["toolName"] as? String ?? "")
        }

        let payload: [String: Any] = [
            "scope": normalizedScope,
            "windowCount": total,
            "totalCalls": total,
            "succeeded": succeeded,
            "failed": failed,
            "denied": denied,
            "cancelled": cancelled,
            "successRate": successRate,
            "failureRate": failureRate,
            "avgDurationMs": avgDurationMs,
            "p95DurationMs": p95DurationMs,
            "byTool": byTool,
        ]
        return Self.encodeJSON(payload, fallback: "{}")
    }

    func queryEvents(
        limit: Int = 50,
        kind: String? = nil,
        sinceMs: Int64? = nil
    ) -> [IOSObservabilityEventEntry] {
        let clampedLimit = min(max(limit, 1), Self.maxEvents)
        let kindFilter: IOSObservabilityEventKind?
        if let rawKind = kind?.trimmingCharacters(in: .whitespacesAndNewlines), !rawKind.isEmpty {
            guard let parsed = IOSObservabilityEventKind(rawValue: rawKind) else {
                return []
            }
            kindFilter = parsed
        } else {
            kindFilter = nil
        }

        return lock.withLock {
            let filtered = events.filter { event in
                if let kindFilter, event.kind != kindFilter { return false }
                if let sinceMs, event.ts < sinceMs { return false }
                return true
            }
            return Array(filtered.suffix(clampedLimit))
        }
    }

    func eventsJSON(
        limit: Int = 50,
        kind: String? = nil,
        sinceMs: Int64? = nil
    ) -> String {
        let entries = queryEvents(limit: limit, kind: kind, sinceMs: sinceMs).map(\.jsonObject)
        return Self.encodeJSON(entries, fallback: "[]")
    }

    /// Builds sanitized installed plugin snapshot matching contract §3.2 for `host.plugins()`.
    static func pluginsJSON(from pluginStore: IOSPluginFileStore) -> String {
        let inventory = pluginStore.listPluginInventory()
        var rows: [[String: Any]] = inventory.installed.map { item in
            [
                "id": item.package.manifest.id,
                "name": item.package.manifest.name,
                "version": item.package.manifest.version,
                "enabled": item.isEnabled,
                "tools": item.package.tools.map(\.toolId).sorted(),
                "packageHash": item.package.hash,
                "errorCode": NSNull(),
            ]
        }
        for unreadable in inventory.unreadable {
            rows.append([
                "id": sanitizeIdentifier(unreadable.id, fallback: "unreadable"),
                "name": sanitizeIdentifier(unreadable.id, fallback: "unreadable"),
                "version": "",
                "enabled": false,
                "tools": [String](),
                "packageHash": "",
                "errorCode": "unreadable_plugin",
            ])
        }
        rows.sort { ($0["id"] as? String ?? "") < ($1["id"] as? String ?? "") }
        return encodeJSON(rows, fallback: "[]")
    }

    // MARK: - Deterministic Verification Linking

    private static let workspaceMutatingTools: Set<String> = [
        "workspace_file_write", "workspace_file_edit", "workspace_file_move", "workspace_artifact_delete",
        "file_write", "file_edit", "file_move", "file_delete",
    ]
    private static let workspaceReadExactTools: Set<String> = [
        "workspace_file_read", "workspace_artifact_read", "file_read",
    ]
    private static let workspaceReadScopeTools: Set<String> = [
        "workspace_file_list", "workspace_file_search", "file_list", "file_search",
    ]
    private static let pluginMutatingTools: Set<String> = [
        "plugin_enable", "plugin_disable", "plugin_delete",
    ]
    private static let phoneMutatingTools: Set<String> = [
        "phone_act", "phone_launch_app", "phone_run_goal", "phone_run_flow",
        "phone_scroll_until", "phone_return_to_amber", "phone_add_app", "phone_stop",
    ]
    private static let phoneObserveTools: Set<String> = [
        "phone_observe", "phone_status",
    ]
    private static let knownReadOnlyTools: Set<String> = [
        "tool_search", "tools_list", "plugins_list", "plugin_sdk", "runtime_status",
        "plugin_validate", "plugin_test", "recipes_list", "recipe_validate",
        "skills_list", "use_skill", "skill_validate",
        "mcp_list", "mcp_describe_tool",
        "session_search", "session_read", "history_search", "history_fetch", "chat_episode_recall",
        "provider_config_status", "theme_pack_status", "ssh_profile_list", "ssh_key_list",
        "phone_apps", "phone_control_preflight", "phone_collect_list",
        "search_web", "scrape_web", "exa_search", "exa_contents", "exa_answer", "exa_find_similar",
        "ask_user", "current_time", "current_location",
        "weather_read", "health_summary_read", "health_detail_read",
        "calendar_events_list", "reminders_list",
        "agent_soul_get", "bot_list", "personal_todo_list",
        "device_list", "relay_list", "wake_list", "voice_companion_status",
    ]

    private static func classifyRole(
        toolName: String,
        args: [String: Any]?,
        isReadOnlyOverride: Bool?
    ) -> TargetRole {
        if workspaceMutatingTools.contains(toolName) { return .workspaceMutating }
        if workspaceReadExactTools.contains(toolName) { return .workspaceReadExact }
        if workspaceReadScopeTools.contains(toolName) { return .workspaceReadScope }
        if toolName == "plugin_import" { return .pluginImport }
        if pluginMutatingTools.contains(toolName) { return .pluginMutating }
        if toolName == "plugin_validate" { return .pluginValidate }
        if toolName == "plugin_test" { return .pluginTest }
        if toolName == "plugins_list" { return .pluginList }
        if let pluginId = pluginIdFromToolName(toolName) {
            return .pluginInvocation(pluginId, isReadOnly: isReadOnlyOverride ?? false)
        }
        if phoneMutatingTools.contains(toolName) { return .phoneMutating }
        if phoneObserveTools.contains(toolName) { return .phoneObserve }
        if toolName == "phone_system" {
            let action = (args?["action"] as? String)?.lowercased()
            return (action == "observe" || action == "lock_state") ? .phoneObserve : .phoneMutating
        }
        if toolName == "phone_clipboard" {
            let action = (args?["action"] as? String)?.lowercased() ?? "read"
            return action == "write" ? .phoneMutating : .readOnly
        }
        if let isReadOnlyOverride {
            return isReadOnlyOverride ? .readOnly : .mutating
        }
        if knownReadOnlyTools.contains(toolName) { return .readOnly }
        return .mutating
    }

    private static func isDefaultNotApplicable(_ role: TargetRole) -> Bool {
        switch role {
        case .workspaceReadExact, .workspaceReadScope, .pluginValidate, .pluginTest,
             .pluginList, .phoneObserve, .readOnly:
            return true
        case .pluginInvocation(_, let isReadOnly):
            return isReadOnly
        case .workspaceMutating, .pluginImport, .pluginMutating,
             .phoneMutating, .mutating:
            return false
        }
    }

    private static func extractTargetKeys(
        role: TargetRole,
        toolName: String,
        args: [String: Any]?,
        output: [String: Any]?
    ) -> [TargetKey] {
        var keys: [TargetKey] = []
        switch role {
        case .workspaceMutating, .workspaceReadExact, .workspaceReadScope:
            for field in ["path", "file_path", "workspace_path", "destination_path", "to_path", "directory", "prefix"] {
                if let raw = args?[field] as? String,
                   let normalized = normalizeWorkspacePath(raw) {
                    keys.append(.workspacePath(normalized))
                }
            }
            if keys.isEmpty, case .workspaceReadScope = role {
                keys.append(.workspacePath("/workspace"))
            }
        case .pluginImport, .pluginValidate, .pluginTest:
            if let rawId = (output?["id"] as? String) ?? (args?["id"] as? String) ?? (args?["plugin_id"] as? String),
               let id = normalizedPluginId(rawId) {
                keys.append(.pluginId(id))
            }
            for field in ["workspace_directory", "workspace_path"] {
                if let raw = args?[field] as? String,
                   let normalized = normalizeWorkspacePath(raw) {
                    keys.append(.pluginWorkspaceDir(normalized))
                }
            }
        case .pluginMutating:
            if let rawId = (args?["id"] as? String) ?? (output?["id"] as? String),
               let id = normalizedPluginId(rawId) {
                keys.append(.pluginId(id))
            }
        case .pluginInvocation(let pluginId, _):
            keys.append(.pluginId(pluginId))
        case .phoneMutating, .phoneObserve:
            let bundleId = (args?["bundle_id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            keys.append(.phoneUI(bundleId?.isEmpty == false ? bundleId : nil))
        case .pluginList, .readOnly, .mutating:
            break
        }
        return keys
    }

    private static func findVerifiedTargetIndex(
        forRole role: TargetRole,
        targetKeys: [TargetKey],
        in earlier: [StoredExecution]
    ) -> Int? {
        switch role {
        case .workspaceReadExact:
            let readPaths = targetKeys.compactMap { key -> String? in
                if case .workspacePath(let path) = key { return path }
                return nil
            }
            guard !readPaths.isEmpty else { return nil }
            for idx in earlier.indices.reversed() {
                let candidate = earlier[idx]
                guard candidate.entry.status == .succeeded,
                      case .workspaceMutating = candidate.role else { continue }
                let mutatedPaths = candidate.targetKeys.compactMap { key -> String? in
                    if case .workspacePath(let path) = key { return path }
                    return nil
                }
                if mutatedPaths.contains(where: { readPaths.contains($0) }) {
                    return idx
                }
            }
            return nil

        case .workspaceReadScope:
            let scopeDirs = targetKeys.compactMap { key -> String? in
                if case .workspacePath(let path) = key { return path }
                return nil
            }
            guard !scopeDirs.isEmpty else { return nil }
            for idx in earlier.indices.reversed() {
                let candidate = earlier[idx]
                guard candidate.entry.status == .succeeded,
                      case .workspaceMutating = candidate.role else { continue }
                let mutatedPaths = candidate.targetKeys.compactMap { key -> String? in
                    if case .workspacePath(let path) = key { return path }
                    return nil
                }
                if mutatedPaths.contains(where: { targetPath in
                    scopeDirs.contains(where: { scopeDir in
                        targetPath == scopeDir || targetPath.hasPrefix(scopeDir + "/")
                    })
                }) {
                    return idx
                }
            }
            return nil

        case .pluginTest:
            guard !targetKeys.isEmpty else { return nil }
            let keySet = Set(targetKeys)
            for idx in earlier.indices.reversed() {
                let candidate = earlier[idx]
                guard candidate.entry.status == .succeeded else { continue }
                switch candidate.role {
                case .pluginImport, .pluginValidate:
                    if candidate.targetKeys.contains(where: { keySet.contains($0) }) {
                        return idx
                    }
                default:
                    continue
                }
            }
            return nil

        case .pluginList:
            for idx in earlier.indices.reversed() {
                let candidate = earlier[idx]
                guard candidate.entry.status == .succeeded else { continue }
                switch candidate.role {
                case .pluginImport, .pluginMutating:
                    return idx
                default:
                    continue
                }
            }
            return nil

        case .pluginInvocation(let pluginId, _):
            let key = TargetKey.pluginId(pluginId)
            for idx in earlier.indices.reversed() {
                let candidate = earlier[idx]
                guard candidate.entry.status == .succeeded else { continue }
                switch candidate.role {
                case .pluginImport, .pluginMutating:
                    if candidate.targetKeys.contains(key) {
                        return idx
                    }
                default:
                    continue
                }
            }
            return nil

        case .phoneObserve:
            let requestedBundle: String? = targetKeys.compactMap { key -> String? in
                if case .phoneUI(let bundle) = key { return bundle }
                return nil
            }.first
            for idx in earlier.indices.reversed() {
                let candidate = earlier[idx]
                guard candidate.entry.status == .succeeded,
                      case .phoneMutating = candidate.role else { continue }
                if let requestedBundle {
                    let candidateBundle = candidate.targetKeys.compactMap { key -> String? in
                        if case .phoneUI(let bundle) = key { return bundle }
                        return nil
                    }.first
                    if candidateBundle == nil || candidateBundle == requestedBundle {
                        return idx
                    }
                } else {
                    return idx
                }
            }
            return nil

        default:
            return nil
        }
    }

    // MARK: - Helpers & Sanitization

    private static func pluginIdFromToolName(_ toolName: String) -> String? {
        guard toolName.hasPrefix("plugin__") else { return nil }
        let rest = toolName.dropFirst("plugin__".count)
        guard let separator = rest.range(of: "__") else { return nil }
        let id = String(rest[..<separator.lowerBound])
        return normalizedPluginId(id)
    }

    private static func normalizedPluginId(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty, trimmed.count <= 64 else { return nil }
        return trimmed
    }

    private static func normalizeWorkspacePath(_ raw: String) -> String? {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return nil }
        while value.contains("//") {
            value = value.replacingOccurrences(of: "//", with: "/")
        }
        if value == "/workspace" || value == "/workspace/" || value == "." || value == "/" {
            return "/workspace"
        }
        if !value.hasPrefix("/workspace/") {
            if value.hasPrefix("/") {
                value = "/workspace" + value
            } else {
                value = "/workspace/" + value
            }
        }
        var segments: [String] = []
        for component in value.split(separator: "/") {
            let part = String(component)
            if part == "." || part.isEmpty { continue }
            if part == ".." {
                if segments.count > 1 { segments.removeLast() }
            } else {
                segments.append(part)
            }
        }
        guard !segments.isEmpty else { return "/workspace" }
        return "/" + segments.joined(separator: "/")
    }

    private static func parseJSONObject(_ raw: String) -> [String: Any]? {
        guard let data = raw.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return obj
    }

    private static func sanitizeIdentifier(_ raw: String, fallback: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return fallback }
        return String(trimmed.prefix(64))
    }

    private static func sanitizeTarget(_ raw: String) -> String {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return "unknown" }
        // Never leak URL query parameters, fragments, or userinfo credentials.
        if let schemeRange = value.range(of: "://"),
           let url = URL(string: value),
           let host = url.host, !host.isEmpty {
            let path = url.path
            value = host + (path.isEmpty ? "" : path)
            _ = schemeRange
        } else {
            if let queryIdx = value.firstIndex(of: "?") {
                value = String(value[..<queryIdx])
            }
            if let hashIdx = value.firstIndex(of: "#") {
                value = String(value[..<hashIdx])
            }
        }
        value = value.replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return "unknown" }
        return String(value.prefix(64))
    }

    /// Accepts only short structured code tokens (never free-form text/args/paths/secrets).
    private static func sanitizeCode(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 48 else { return nil }
        guard !trimmed.contains("://"), !trimmed.contains("?"), !trimmed.contains("=") else { return nil }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_.-:")
        guard trimmed.unicodeScalars.allSatisfy({ allowed.contains($0) }) else { return nil }
        return trimmed
    }

    private static func round4(_ value: Double) -> Double {
        (value * 10_000).rounded() / 10_000
    }

    private static func averageDuration(_ durations: [Int]) -> Int {
        guard !durations.isEmpty else { return 0 }
        let total = durations.reduce(0, +)
        return Int((Double(total) / Double(durations.count)).rounded())
    }

    private static func p95Duration(_ durations: [Int]) -> Int {
        guard !durations.isEmpty else { return 0 }
        let sorted = durations.sorted()
        let index = min(sorted.count - 1, max(0, Int(ceil(0.95 * Double(sorted.count))) - 1))
        return sorted[index]
    }

    private static func encodeJSON(_ object: Any, fallback: String) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
              let text = String(data: data, encoding: .utf8) else {
            return fallback
        }
        return text
    }

    static func nowMs() -> Int64 {
        Int64((Date().timeIntervalSince1970 * 1_000).rounded())
    }
}
