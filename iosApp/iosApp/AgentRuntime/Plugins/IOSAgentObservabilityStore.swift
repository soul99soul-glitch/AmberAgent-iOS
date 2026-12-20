import Foundation
@preconcurrency import Shared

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
        case workspaceDirectory(String)
        case workspaceFileID(String)
        case pluginHash(String)
        case pluginId(String)
        case pluginWorkspaceDir(String)
        case phoneUI(String?, String?)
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
        let targetKeys: Set<TargetKey>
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
        status statusOverride: IOSObservabilityExecutionStatus? = nil,
        durationMs: Int,
        errorCode: String? = nil,
        isReadOnlyOverride: Bool? = nil,
        phoneReadback: (bundle: String, priorObservation: String)? = nil,
        timestampMs: Int64 = IOSAgentObservabilityStore.nowMs()
    ) {
        let normalizedRunId = runId.trimmingCharacters(in: .whitespacesAndNewlines)
        let safeCallId = Self.sanitizeIdentifier(callId, fallback: UUID().uuidString)
        let safeToolName = Self.sanitizeIdentifier(toolName, fallback: "unknown_tool")
        let safeDuration = max(0, durationMs)
        let output = outputText.flatMap(Self.parseJSONObject)
        let inferred = Self.inferOutcome(output)
        let status = statusOverride ?? inferred.status
        let code = errorCode ?? (statusOverride == nil ? inferred.errorCode : nil)
        let safeErrorCode = status == .succeeded ? nil : Self.sanitizeCode(code)
        let args = Self.parseJSONObject(argumentsJSON)
        let role = Self.classifyRole(
            toolName: safeToolName,
            args: args,
            argumentsJSON: argumentsJSON,
            isReadOnlyOverride: isReadOnlyOverride
        )
        let targetKeys = Set(Self.extractTargetKeys(
            role: role,
            toolName: safeToolName,
            args: args,
            output: output,
            phoneReadback: phoneReadback
        ))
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
                targetKeys: Self.retainsTargets(role) && status == .succeeded ? targetKeys : []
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

        let kind: IOSObservabilityEventKind
        if safeToolName == "mcp_call" || ToolKt.isExpandedMcpToolName(name: safeToolName)
            || IOSMcpManagementToolCatalog.toolNames.contains(safeToolName) {
            kind = .mcp
        } else if IOSRelayToolCatalog.toolNames.contains(safeToolName) {
            kind = .crossDevice
        } else {
            return
        }
        recordEvent(kind: kind, target: safeToolName,
                    outcome: status == .succeeded ? "delivered" : status.rawValue, code: safeErrorCode)
    }

    /// Infers sanitized status and error code from a tool output payload without retaining the payload.
    static func inferOutcome(
        from outputText: String?
    ) -> (status: IOSObservabilityExecutionStatus, errorCode: String?) {
        inferOutcome(outputText.flatMap(parseJSONObject))
    }

    // Output fields, including "code" and "policy", may be arbitrary MCP response text.
    // Translate recognized outcomes to host constants, never propagate their values.
    private static func inferOutcome(
        _ obj: [String: Any]?
    ) -> (status: IOSObservabilityExecutionStatus, errorCode: String?) {
        guard let obj else { return (.succeeded, nil) }
        let status = (obj["status"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if obj["denied"] as? Bool == true || status == "denied" { return (.denied, "denied") }
        switch status {
        case "cancelled", "canceled": return (.cancelled, "cancelled")
        case "timeout", "timed_out": return (.failed, "timeout")
        case "outcome_unknown", "unknown_after_action", "unknown": return (.failed, "outcome_unknown")
        case "test_failed": return (.failed, "test_failed")
        case "failed", "error": return (.failed, "failed")
        default: break
        }
        if obj["ok"] as? Bool == false || (obj["ok"] == nil && obj["error"] is String) {
            return (.failed, "failed")
        }
        if status == "running" || status == "pending" { return (.pending, nil) }
        return (.succeeded, nil)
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
                "name": sanitizedLabel(item.package.manifest.name, fallback: item.package.manifest.id),
                "version": sanitizedLabel(item.package.manifest.version, fallback: ""),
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
        "phone_scroll_until", "phone_return_to_amber",
    ]

    private static func classifyRole(
        toolName: String,
        args: [String: Any]?,
        argumentsJSON: String,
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
        if toolName == "phone_observe" { return .phoneObserve }
        if toolName == "phone_system" {
            let action = (args?["action"] as? String)?.lowercased()
            return action == "observe" || action == "lock_state" ? .readOnly : .phoneMutating
        }
        if toolName == "phone_clipboard" {
            let action = (args?["action"] as? String)?.lowercased() ?? "read"
            return action == "write" ? .phoneMutating : .readOnly
        }
        if let isReadOnlyOverride {
            return isReadOnlyOverride ? .readOnly : .mutating
        }
        if toolName == "plugin_sdk" { return .readOnly }
        let effect = IOSToolEffectClassMapping.forToolName(toolName, input: argumentsJSON)
        return effect == .pure || effect == .networkRead ? .readOnly : .mutating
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

    private static func retainsTargets(_ role: TargetRole) -> Bool {
        switch role {
        case .workspaceMutating, .pluginImport, .pluginValidate, .phoneMutating: true
        default: false
        }
    }

    private static func extractTargetKeys(
        role: TargetRole,
        toolName: String,
        args: [String: Any]?,
        output: [String: Any]?,
        phoneReadback: (bundle: String, priorObservation: String)?
    ) -> [TargetKey] {
        func path(_ value: Any?) -> String? {
            (value as? String).flatMap(normalizeWorkspacePath)
        }
        switch role {
        case .workspaceMutating, .workspaceReadExact:
            // The Workspace store resolves file_id before path and returns the actual
            // destination after a move. Ignore unused argument fields.
            if toolName.hasPrefix("workspace_artifact_") { return [] }
            if let resolved = path(output?["path"]) {
                var keys: [TargetKey] = [.workspacePath(resolved)]
                if let id = output?["id"] as? String { keys.append(.workspaceFileID(id)) }
                return keys
            }
            if toolName.hasSuffix("_move") {
                return path(args?["destination_path"]).map { [.workspacePath($0)] } ?? []
            }
            if !toolName.hasSuffix("_write"), let id = args?["file_id"] as? String, !id.isEmpty {
                return [.workspaceFileID(id)]
            }
            return path(args?["path"]).map { [.workspacePath($0)] } ?? []
        case .workspaceReadScope:
            // Search has no path parameter. A successful unrelated search/list cannot
            // confirm a write just because both happened under /workspace.
            if let rows = (output?["results"] ?? output?["files"]) as? [[String: Any]] {
                return rows.compactMap { path($0["path"]).map(TargetKey.workspacePath) }
            }
            if toolName == "workspace_file_search" { return [] }
            return path(args?["path"]).map { [.workspaceDirectory($0)] } ?? []
        case .pluginImport, .pluginValidate, .pluginTest:
            var keys: [TargetKey] = []
            if let hash = (output?["candidate_hash"] ?? output?["hash"]) as? String, !hash.isEmpty {
                keys.append(.pluginHash(hash))
            }
            if let directory = path(args?["workspace_directory"]) {
                keys.append(.pluginWorkspaceDir(directory))
            }
            let requestedID = keys.isEmpty ? args?["id"] ?? args?["plugin_id"] : nil
            if let raw = (output?["id"] ?? requestedID) as? String, let id = normalizedPluginId(raw) {
                keys.append(.pluginId(id))
            }
            return keys
        case .pluginInvocation(let pluginId, _):
            return [.pluginId(pluginId)]
        case .pluginList:
            return (output?["plugins"] as? [[String: Any]] ?? []).compactMap {
                ($0["id"] as? String).flatMap(normalizedPluginId).map(TargetKey.pluginId)
            }
        case .phoneMutating, .phoneObserve:
            if let verification = output?["verification"] as? [String: Any],
               verification["status"] as? String != "satisfied" { return [] }
            let bundle = (output?["bundle_id"] ?? args?["bundle_id"]) as? String
            if let phoneReadback { return [.phoneUI(phoneReadback.bundle, phoneReadback.priorObservation)] }
            if output != nil && bundle == nil { return [] }
            return [.phoneUI(bundle, output?["observation_id"] as? String)]
        case .pluginMutating, .readOnly, .mutating:
            return []
        }
    }

    private static func findVerifiedTargetIndex(
        forRole role: TargetRole,
        targetKeys keys: Set<TargetKey>,
        in earlier: [StoredExecution]
    ) -> Int? {
        guard !keys.isEmpty else { return nil }
        switch role {
        case .workspaceReadExact, .workspaceReadScope:
            return earlier.lastIndex { candidate in
                guard case .workspaceMutating = candidate.role else { return false }
                return candidate.targetKeys.contains { target in
                    if keys.contains(target) { return true }
                    guard case .workspacePath(let file) = target, keys.count == 1,
                          case .workspaceDirectory(let prefix) = keys.first else { return false }
                    return file == prefix || file.hasPrefix(prefix + "/")
                }
            }
        case .pluginTest:
            let hash = keys.first { key in
                if case .pluginHash = key { return true }
                return false
            }
            return earlier.lastIndex { candidate in
                switch candidate.role {
                case .pluginImport, .pluginValidate:
                    if let hash { return candidate.targetKeys.contains(hash) }
                    return !keys.isDisjoint(with: candidate.targetKeys)
                default: return false
                }
            }
        case .pluginList, .pluginInvocation:
            return earlier.lastIndex { candidate in
                guard case .pluginImport = candidate.role else { return false }
                return !keys.isDisjoint(with: candidate.targetKeys)
            }
        case .phoneObserve:
            guard let index = earlier.lastIndex(where: { $0.entry.toolName.hasPrefix("phone_") }),
                  case .phoneMutating = earlier[index].role, earlier[index].targetKeys == keys else { return nil }
            return index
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
        if value == "/workspace" || value == "/workspace/" { return "/workspace" }
        if value.hasPrefix("/workspace/") { value.removeFirst("/workspace/".count) }
        value = value.replacingOccurrences(of: "\\", with: "/")
        let parts = value.split(separator: "/")
        guard !value.hasPrefix("/"), !value.contains(":"), !parts.isEmpty,
              !parts.contains("."), !parts.contains("..") else { return nil }
        return "/workspace/" + parts.joined(separator: "/")
    }

    private static func parseJSONObject(_ raw: String) -> [String: Any]? {
        guard let data = raw.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return obj
    }

    private static let identifierCharacters = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_.-:")

    private static func sanitizeIdentifier(_ raw: String, fallback: @autoclosure () -> String) -> String {
        guard !raw.isEmpty, raw.utf8.count <= 192,
              raw.unicodeScalars.allSatisfy({ identifierCharacters.contains($0) }),
              IOSCredentialRedactor.redactCredentials(raw) == raw else { return fallback() }
        return raw
    }

    private static func sanitizedLabel(_ raw: String, fallback: String) -> String {
        guard !raw.contains("://"), !raw.contains("?"), !raw.contains("@"),
              !raw.contains(where: \.isNewline),
              IOSCredentialRedactor.redactCredentials(raw) == raw else { return fallback }
        return String(raw.prefix(80))
    }

    private static func sanitizeTarget(_ raw: String) -> String {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return "unknown" }
        // Never leak URL query parameters, fragments, or userinfo credentials.
        if value.contains("://"),
           let url = URL(string: value),
           let host = url.host, !host.isEmpty {
            let path = url.path
            value = host + path
        } else {
            if let queryIdx = value.firstIndex(of: "?") {
                value = String(value[..<queryIdx])
            }
            if let hashIdx = value.firstIndex(of: "#") {
                value = String(value[..<hashIdx])
            }
        }
        guard !value.contains("://"), !value.contains("="), !value.contains("@") else { return "unknown" }
        return String(sanitizedLabel(value, fallback: "unknown").prefix(64))
    }

    private static func sanitizeCode(_ raw: String?) -> String? {
        guard let raw, !raw.isEmpty, raw.utf8.count <= 48,
              raw.unicodeScalars.allSatisfy({ identifierCharacters.contains($0) }),
              IOSCredentialRedactor.redactCredentials(raw) == raw else { return nil }
        return raw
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
