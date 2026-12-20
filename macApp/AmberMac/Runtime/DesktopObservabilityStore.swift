import CryptoKit
import Foundation

// MARK: - §3 Read-Only Self-Observability Store (Execution Ring + Event Ring + Metrics)

enum DesktopObservabilityCallStatus: String, Codable, Equatable, Sendable {
    case succeeded
    case failed
    case denied
    case cancelled
    case pending
}

enum DesktopObservabilityVerificationStatus: String, Codable, Equatable, Sendable {
    case unverified
    case verified
    case verificationFailed = "verification_failed"
    case notApplicable = "not_applicable"
}

enum DesktopObservabilityEventKind: String, CaseIterable, Codable, Equatable, Sendable {
    case approval
    case plugin
    case mcp
    case crossDevice = "cross_device"
    case lifecycle
}

/// Internal non-exposed target identifier used ONLY for deterministic verification pairing within a run.
/// Never serialized or returned to JavaScript.
enum DesktopObservabilityTargetKey: Equatable, Sendable {
    case file(String)
    case directory(String)
    case plugin(String)
    case pluginDir(String)
}

struct DesktopObservabilityExecutionEntry: Equatable, Sendable {
    let runID: String
    let timestampMs: Int64
    let callId: String
    let toolName: String
    let sequence: Int
    var status: DesktopObservabilityCallStatus
    var durationMs: Int
    var errorCode: String?
    var verificationStatus: DesktopObservabilityVerificationStatus
    var verificationOf: String?
    /// Internal-only: never serialized to JS.
    let targetKey: DesktopObservabilityTargetKey?
    let secondaryTargetKey: DesktopObservabilityTargetKey?

    /// Exact 8 v1 fields per §3.1 contract.
    var publicDictionary: [String: Any] {
        [
            "callId": callId,
            "toolName": toolName,
            "sequence": sequence,
            "status": status.rawValue,
            "durationMs": durationMs,
            "errorCode": errorCode ?? NSNull(),
            "verificationStatus": verificationStatus.rawValue,
            "verificationOf": verificationOf ?? NSNull(),
        ]
    }
}

struct DesktopObservabilityEventEntry: Equatable, Sendable {
    let ts: Int64
    let kind: DesktopObservabilityEventKind
    let target: String
    let outcome: String
    let code: String?

    var publicDictionary: [String: Any] {
        [
            "ts": ts,
            "kind": kind.rawValue,
            "target": target,
            "outcome": outcome,
            "code": code ?? NSNull(),
        ]
    }
}

struct DesktopObservabilityCatalogEntry: Equatable, Sendable {
    let name: String
    let description: String
    let parametersJSON: String
    let needsApproval: Bool
    let source: String

    var publicDictionary: [String: Any] {
        let paramsObj: [String: Any]
        if let data = parametersJSON.data(using: .utf8),
           let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            paramsObj = parsed
        } else {
            paramsObj = [:]
        }
        let required = (paramsObj["required"] as? [String]) ?? []
        return [
            "name": name,
            "description": DesktopObservabilityStore.publicText(description),
            "parameters": DesktopObservabilityStore.publicSchema(paramsObj),
            "required": required,
            "needsApproval": needsApproval,
            "source": source,
        ]
    }
}

struct DesktopObservabilityPluginEntry: Equatable, Sendable {
    let id: String
    let name: String
    let version: String
    let enabled: Bool
    let tools: [String]
    let packageHash: String
    let errorCode: String?

    var publicDictionary: [String: Any] {
        [
            "id": id,
            "name": DesktopObservabilityStore.publicText(name),
            "version": DesktopObservabilityStore.publicText(version),
            "enabled": enabled,
            "tools": tools,
            "packageHash": packageHash,
            "errorCode": errorCode ?? NSNull(),
        ]
    }
}

/// Thread-safe bounded ring store for macOS read-only self-observability (`host.*`).
/// Strictly privacy-sanitized by construction: never stores raw tool arguments, tool output bodies,
/// credentials, URLs with secrets, or chat message contents.
final class DesktopObservabilityStore: @unchecked Sendable {
    static let shared = DesktopObservabilityStore()

    static let maxExecutionEntries = 300
    static let maxEventEntries = 150

    private let lock = NSLock()
    private var executions: [DesktopObservabilityExecutionEntry] = []
    private var runSequences: [String: Int] = [:]
    private var events: [DesktopObservabilityEventEntry] = []
    private let clockMs: @Sendable () -> Int64

    init(clockMs: @escaping @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) }) {
        self.clockMs = clockMs
    }

    func reset() {
        lock.withLock {
            executions.removeAll()
            runSequences.removeAll()
            events.removeAll()
        }
    }

    // MARK: - Recording Tool Execution Metadata

    @discardableResult
    func recordToolExecution(
        runID: String,
        callId: String,
        toolName: String,
        effect: DesktopToolEffect,
        status: DesktopObservabilityCallStatus,
        durationMs: Int,
        errorCode: String? = nil,
        argumentsJSON: String? = nil,
        resolvedPluginID: String? = nil,
        timestampMs: Int64? = nil
    ) -> DesktopObservabilityExecutionEntry {
        let cleanRunID = runID.trimmingCharacters(in: .whitespacesAndNewlines)
        let nowMs = timestampMs ?? clockMs()
        let safeDuration = max(0, durationMs)
        let sanitizedCode = Self.sanitizeCode(errorCode)
        let (primaryKey, secondaryKey) = Self.extractTargetKeys(
            toolName: toolName,
            argumentsJSON: argumentsJSON,
            resolvedPluginID: resolvedPluginID
        )
        let isMutating = Self.isMutatingTool(toolName: toolName, effect: effect)

        return lock.withLock {
            let nextSeq = (runSequences[cleanRunID] ?? 0) + 1
            runSequences[cleanRunID] = nextSeq

            var verificationStatus: DesktopObservabilityVerificationStatus = isMutating ? .unverified : .notApplicable
            var verificationOf: String? = nil

            if let pendingIndex = executions.lastIndex(where: {
                $0.runID == cleanRunID && $0.status == .pending && $0.callId == callId && $0.toolName == toolName
            }) {
                executions.remove(at: pendingIndex)
            }
            if !cleanRunID.isEmpty,
               (status == .succeeded || status == .failed),
               let targetIndex = findVerificationTargetIndexLocked(
                   runID: cleanRunID,
                   verifierToolName: toolName,
                   primaryKey: primaryKey,
                   secondaryKey: secondaryKey
               ) {
                verificationOf = executions[targetIndex].callId
                executions[targetIndex].verificationStatus = (status == .succeeded) ? .verified : .verificationFailed
                if isMutating {
                    verificationStatus = .unverified
                }
            }

            let entry = DesktopObservabilityExecutionEntry(
                runID: cleanRunID,
                timestampMs: nowMs,
                callId: Self.sanitizeIdentifier(callId, fallback: "call_\(nextSeq)"),
                toolName: Self.sanitizeIdentifier(toolName, fallback: "unknown"),
                sequence: nextSeq,
                status: status,
                durationMs: safeDuration,
                errorCode: sanitizedCode,
                verificationStatus: verificationStatus,
                verificationOf: verificationOf,
                targetKey: primaryKey,
                secondaryTargetKey: secondaryKey
            )
            executions.append(entry)
            if executions.count > Self.maxExecutionEntries {
                executions.removeFirst(executions.count - Self.maxExecutionEntries)
            }
            // Keep runSequences bounded to active runs present in ring.
            if runSequences.count > Self.maxExecutionEntries {
                let activeRuns = Set(executions.map(\.runID))
                runSequences = runSequences.filter { activeRuns.contains($0.key) }
            }
            return entry
        }
    }

    // MARK: - Recording Whitelisted Lifecycle Events

    func recordEvent(
        kind: DesktopObservabilityEventKind,
        target: String,
        outcome: String,
        code: String? = nil,
        timestampMs: Int64? = nil
    ) {
        let entry = DesktopObservabilityEventEntry(
            ts: timestampMs ?? clockMs(),
            kind: kind,
            target: Self.sanitizeTarget(target),
            outcome: Self.sanitizeIdentifier(outcome, fallback: "unknown"),
            code: Self.sanitizeCode(code)
        )
        lock.withLock {
            events.append(entry)
            if events.count > Self.maxEventEntries {
                events.removeFirst(events.count - Self.maxEventEntries)
            }
        }
    }

    // MARK: - §3.1 host.executionHistory(options?)

    func executionHistory(currentRunID: String?, limit: Int? = nil) -> [DesktopObservabilityExecutionEntry] {
        guard let runID = currentRunID?.trimmingCharacters(in: .whitespacesAndNewlines), !runID.isEmpty else {
            return []
        }
        let clampedLimit = min(max(limit ?? 100, 1), 200)
        return lock.withLock {
            let scoped = executions
                .filter { $0.runID == runID }
                .sorted { $0.sequence < $1.sequence }
            if scoped.count > clampedLimit {
                return Array(scoped.suffix(clampedLimit))
            }
            return scoped
        }
    }

    func executionHistoryJSON(currentRunID: String?, options: [String: Any]? = nil) -> String {
        let limit = Self.intValue(options?["limit"])
        let records = executionHistory(currentRunID: currentRunID, limit: limit).map(\.publicDictionary)
        return Self.encodeJSON(records) ?? "[]"
    }

    // MARK: - §3.3 host.metrics(options?)

    func metricsDictionary(currentRunID: String?, options: [String: Any]? = nil) -> [String: Any] {
        let requestedScope = (options?["scope"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let scope = requestedScope == "current_task" ? "current_task" : "recent"
        let sinceMs = Self.int64Value(options?["sinceMs"])

        let filtered: [DesktopObservabilityExecutionEntry] = lock.withLock {
            executions.filter { entry in
                if scope == "current_task" {
                    guard let runID = currentRunID?.trimmingCharacters(in: .whitespacesAndNewlines), !runID.isEmpty else {
                        return false
                    }
                    guard entry.runID == runID else { return false }
                }
                if let sinceMs, entry.timestampMs < sinceMs {
                    return false
                }
                return true
            }
        }

        let total = filtered.count
        let succeeded = filtered.filter { $0.status == .succeeded }.count
        let failed = filtered.filter { $0.status == .failed }.count
        let denied = filtered.filter { $0.status == .denied }.count
        let cancelled = filtered.filter { $0.status == .cancelled }.count
        let durations = filtered.map(\.durationMs)

        let grouped = Dictionary(grouping: filtered, by: \.toolName)
        let byTool: [[String: Any]] = grouped.map { toolName, items in
            let toolCount = items.count
            let toolSucceeded = items.filter { $0.status == .succeeded }.count
            let toolFailed = items.filter { $0.status == .failed }.count
            let toolDurations = items.map(\.durationMs)
            let errorCodes = items.compactMap(\.errorCode)
            let topErrorCode = Self.mostFrequentCode(errorCodes)
            return [
                "toolName": toolName,
                "count": toolCount,
                "succeeded": toolSucceeded,
                "failed": toolFailed,
                "failureRate": Self.rate(toolFailed, total: toolCount),
                "avgDurationMs": Self.average(toolDurations),
                "p95DurationMs": Self.p95(toolDurations),
                "topErrorCode": topErrorCode ?? NSNull(),
            ]
        }.sorted { lhs, rhs in
            let lc = (lhs["count"] as? Int) ?? 0
            let rc = (rhs["count"] as? Int) ?? 0
            if lc != rc { return lc > rc }
            return ((lhs["toolName"] as? String) ?? "") < ((rhs["toolName"] as? String) ?? "")
        }

        return [
            "scope": scope,
            "windowCount": total,
            "totalCalls": total,
            "succeeded": succeeded,
            "failed": failed,
            "denied": denied,
            "cancelled": cancelled,
            "successRate": Self.rate(succeeded, total: total),
            "failureRate": Self.rate(failed, total: total),
            "avgDurationMs": Self.average(durations),
            "p95DurationMs": Self.p95(durations),
            "byTool": byTool,
        ]
    }

    func metricsJSON(currentRunID: String?, options: [String: Any]? = nil) -> String {
        Self.encodeJSON(metricsDictionary(currentRunID: currentRunID, options: options)) ?? "{}"
    }

    // MARK: - §3.4 host.events(options?)

    func queryEvents(options: [String: Any]? = nil) -> [DesktopObservabilityEventEntry] {
        let clampedLimit = min(max(Self.intValue(options?["limit"]) ?? 50, 1), Self.maxEventEntries)
        let sinceMs = Self.int64Value(options?["sinceMs"])
        let rawKind = (options?["kind"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let kindFilter: DesktopObservabilityEventKind?
        if let rawKind, !rawKind.isEmpty {
            guard let parsed = DesktopObservabilityEventKind(rawValue: rawKind) else {
                return []
            }
            kindFilter = parsed
        } else {
            kindFilter = nil
        }

        return lock.withLock {
            let matching = events.filter { entry in
                if let kindFilter, entry.kind != kindFilter { return false }
                if let sinceMs, entry.ts < sinceMs { return false }
                return true
            }
            if matching.count > clampedLimit {
                return Array(matching.suffix(clampedLimit))
            }
            return matching
        }
    }

    func eventsJSON(options: [String: Any]? = nil) -> String {
        Self.encodeJSON(queryEvents(options: options).map(\.publicDictionary)) ?? "[]"
    }

    // MARK: - Helpers (Deterministic Verification Pairing & Sanitization)

    private func findVerificationTargetIndexLocked(
        runID: String,
        verifierToolName: String,
        primaryKey: DesktopObservabilityTargetKey?,
        secondaryKey: DesktopObservabilityTargetKey?
    ) -> Int? {
        // 1. File read verifies an earlier mutating file call on the exact normalized path.
        if Self.fileReadVerifiers.contains(verifierToolName),
           case .file(let path)? = primaryKey {
            return executions.lastIndex { entry in
                entry.runID == runID && entry.status == .succeeded
                    && Self.fileMutators.contains(entry.toolName)
                    && entry.targetKey == .file(path)
            }
        }

        // 2. File list/search verifies an earlier mutating file call under that directory (or workspace root).
        if Self.fileListVerifiers.contains(verifierToolName),
           case .directory(let dir)? = primaryKey {
            return executions.lastIndex { entry in
                guard entry.runID == runID && entry.status == .succeeded,
                      Self.fileMutators.contains(entry.toolName),
                      case .file(let mutatedPath)? = entry.targetKey else { return false }
                if dir.isEmpty { return true }
                return mutatedPath == dir || mutatedPath.hasPrefix(dir + "/")
            }
        }

        // 3. plugin_test verifies an earlier plugin_validate / plugin_import / plugin_install on the same plugin or dir.
        if verifierToolName == "plugin_test" {
            let candidateKeys = [primaryKey, secondaryKey].compactMap { $0 }
            guard !candidateKeys.isEmpty else { return nil }
            return executions.lastIndex { entry in
                guard entry.runID == runID && entry.status == .succeeded,
                      ["plugin_validate", "plugin_import", "plugin_install"].contains(entry.toolName) else { return false }
                if case .plugin(let id) = primaryKey, case .plugin(let earlier) = entry.targetKey {
                    return id == earlier
                }
                let entryKeys = [entry.targetKey, entry.secondaryTargetKey].compactMap { $0 }
                return candidateKeys.contains { entryKeys.contains($0) }
            }
        }

        // 4. plugins_list / plugin_list verifies an earlier plugin_import / plugin_install in the same run.
        if verifierToolName == "plugins_list" || verifierToolName == "plugin_list" {
            return executions.lastIndex { entry in
                entry.runID == runID && entry.status == .succeeded && (entry.toolName == "plugin_import" || entry.toolName == "plugin_install")
            }
        }

        // 5. Invoking plugin__<id>__* verifies an earlier plugin_import / plugin_install for that same plugin id.
        if verifierToolName.hasPrefix("plugin__"),
           case .plugin(let pluginID)? = primaryKey {
            return executions.lastIndex { entry in
                guard entry.runID == runID && entry.status == .succeeded,
                      entry.toolName == "plugin_import" || entry.toolName == "plugin_install" else { return false }
                return entry.targetKey == .plugin(pluginID) || entry.secondaryTargetKey == .plugin(pluginID)
            }
        }

        return nil
    }

    private static let readOnlyToolNames: Set<String> = [
        "file_read", "file_list", "file_search",
        "workspace_file_read", "workspace_file_list",
        "tool_search", "tools_list",
        "plugins_list", "plugin_list", "plugin_sdk", "plugin_validate", "plugin_test",
        "runtime_status", "history_search", "history_fetch",
        "skills_list", "use_skill", "mcp_list", "mcp_describe_tool",
        "list_agents", "schedule_list", "bot_list", "agent_soul_get",
        "get_time_info", "get_current_location", "todo_list", "device_list",
        "search_web", "scrape_web", "exa_search", "exa_contents", "exa_answer", "exa_find_similar",
    ]

    private static let fileMutators: Set<String> = [
        "workspace_file_write", "workspace_file_edit", "workspace_artifact_delete",
        "file_write", "file_edit", "file_move", "file_delete",
    ]

    private static let fileReadVerifiers: Set<String> = [
        "workspace_file_read", "file_read",
    ]

    private static let fileListVerifiers: Set<String> = [
        "workspace_file_list", "file_list", "file_search",
    ]

    private static func isMutatingTool(toolName: String, effect: DesktopToolEffect) -> Bool {
        if readOnlyToolNames.contains(toolName) { return false }
        return effect == .sideEffect || effect == .idempotent
    }

    private static func extractTargetKeys(
        toolName: String,
        argumentsJSON: String?,
        resolvedPluginID: String?
    ) -> (DesktopObservabilityTargetKey?, DesktopObservabilityTargetKey?) {
        let args: [String: Any] = argumentsJSON
            .flatMap { $0.data(using: .utf8) }
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]

        if fileMutators.contains(toolName) || fileReadVerifiers.contains(toolName) {
            let destination = (args["destination_path"] as? String) ?? (args["destination"] as? String) ?? (args["to"] as? String)
            let raw = toolName == "file_move" ? destination : args["path"] as? String
            if let normalized = normalizeRelativePath(raw) {
                return (.file(normalized), nil)
            }
            return (nil, nil)
        }

        if fileListVerifiers.contains(toolName) {
            let raw = (args["path"] as? String) ?? (args["directory"] as? String) ?? ""
            if ["", ".", "./", "/workspace", "/workspace/"].contains(raw) { return (.directory(""), nil) }
            guard let normalized = normalizeRelativePath(raw) else { return (nil, nil) }
            return (.directory(normalized), nil)
        }

        if toolName.hasPrefix("plugin__"),
           let parsed = DesktopPluginStore.parseQualifiedToolName(toolName) {
            return (.plugin(parsed.pluginID), nil)
        }

        if ["plugin_install", "plugin_import", "plugin_validate", "plugin_test",
            "plugin_enable", "plugin_disable", "plugin_delete"].contains(toolName) {
            let rawID = (resolvedPluginID?.trimmingCharacters(in: .whitespacesAndNewlines))
                .flatMap { $0.isEmpty ? nil : $0 }
                ?? ((args["id"] as? String) ?? (args["plugin_id"] as? String))?.trimmingCharacters(in: .whitespacesAndNewlines)
            let rawDir = ["workspace_directory", "path", "archive_path"].compactMap { args[$0] as? String }
                .first { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            let idKey: DesktopObservabilityTargetKey? = rawID.flatMap { $0.isEmpty ? nil : .plugin($0) }
            let dirKey: DesktopObservabilityTargetKey? = normalizePluginDirPath(rawDir).map { .pluginDir($0) }
            return (idKey ?? dirKey, idKey != nil ? dirKey : nil)
        }

        return (nil, nil)
    }

    static func normalizeRelativePath(_ raw: String?) -> String? {
        guard var trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        if trimmed.hasPrefix("/workspace/") {
            trimmed = String(trimmed.dropFirst("/workspace/".count))
        } else if trimmed == "/workspace" {
            return ""
        }
        while trimmed.hasPrefix("./") {
            trimmed = String(trimmed.dropFirst(2))
        }
        guard !trimmed.hasPrefix("/"), !trimmed.split(separator: "/").contains("..") else { return nil }
        let path = trimmed.split(separator: "/").filter { $0 != "." }.joined(separator: "/")
        return path.isEmpty ? nil : path
    }

    private static func normalizePluginDirPath(_ raw: String?) -> String? {
        guard var path = normalizeRelativePath(raw) else { return nil }
        if path.hasSuffix("/plugin.json") {
            path = String(path.dropLast("/plugin.json".count))
        }
        return path.isEmpty ? nil : path
    }

    static func publicText(_ text: String) -> String {
        let clean = DesktopHistoryRedaction.redact(text)
        return clean.replacingOccurrences(of: #"(?i)https?://[^\s]+[?#][^\s]*"#,
                                           with: DesktopHistoryRedaction.mask, options: .regularExpression)
    }

    // Defaults are provider metadata, not required to discover a tool. A plugin can
    // supply a literal credential as a default even for a generically named property.
    static func publicSchema(_ schema: [String: Any]) -> [String: Any] {
        var result = schema
        result.removeValue(forKey: "default")
        if let text = schema["description"] as? String { result["description"] = publicText(text) }
        if let properties = schema["properties"] as? [String: [String: Any]] {
            result["properties"] = properties.mapValues(publicSchema)
        }
        if let items = schema["items"] as? [String: Any] { result["items"] = publicSchema(items) }
        return result
    }

    static func sanitizeTarget(_ raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let qIdx = text.firstIndex(of: "?") {
            text = String(text[..<qIdx])
        }
        if let hashIdx = text.firstIndex(of: "#") {
            text = String(text[..<hashIdx])
        }
        if let url = URL(string: text), let host = url.host, !host.isEmpty {
            text = host
        }
        text = text.components(separatedBy: .newlines).first ?? text
        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return "unknown" }
        return String(publicText(cleaned).prefix(80))
    }

    static func sanitizeIdentifier(_ raw: String, fallback: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_-.:"))
        guard !raw.isEmpty, raw.unicodeScalars.allSatisfy(allowed.contains), DesktopHistoryRedaction.redact(raw) == raw else { return fallback }
        return String(raw.prefix(80))
    }

    static func sanitizeCode(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_-.:"))
        let filtered = String(trimmed.unicodeScalars.filter { allowed.contains($0) })
        guard !filtered.isEmpty else { return nil }
        return String(filtered.prefix(64))
    }

    static func classifyErrorCode(_ message: String) -> String {
        if message.contains("权限") || message.contains("未批准") || message.contains("拒绝") || message.contains("禁止") {
            return "E_PERMISSION_DENIED"
        }
        if message.contains("超时") || message.lowercased().contains("timeout") {
            return "E_TIMEOUT"
        }
        if message.contains("取消") || message.lowercased().contains("cancel") {
            return "E_CANCELLED"
        }
        if message.contains("不存在") || message.contains("找不到") || message.contains("未找到") {
            return "E_NOT_FOUND"
        }
        if message.contains("参数") || message.contains("Schema") || message.contains("无效") || message.contains("缺失") {
            return "E_INVALID_ARGUMENT"
        }
        return "E_EXECUTION_FAILED"
    }

    static func packageHash(manifestJSON: Data, scriptSource: String) -> String {
        var hasher = SHA256()
        hasher.update(data: manifestJSON)
        hasher.update(data: Data("\n".utf8))
        hasher.update(data: Data(scriptSource.utf8))
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func rate(_ numerator: Int, total: Int) -> Double {
        guard total > 0 else { return 0 }
        return ((Double(numerator) / Double(total)) * 10_000).rounded() / 10_000
    }

    private static func average(_ values: [Int]) -> Int {
        guard !values.isEmpty else { return 0 }
        return values.reduce(0, +) / values.count
    }

    private static func p95(_ values: [Int]) -> Int {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        let index = min(sorted.count - 1, max(0, Int(ceil(Double(sorted.count) * 0.95)) - 1))
        return sorted[index]
    }

    private static func mostFrequentCode(_ codes: [String]) -> String? {
        guard !codes.isEmpty else { return nil }
        var counts: [String: Int] = [:]
        for code in codes { counts[code, default: 0] += 1 }
        return counts.sorted { lhs, rhs in
            if lhs.value != rhs.value { return lhs.value > rhs.value }
            return lhs.key < rhs.key
        }.first?.key
    }

    private static func intValue(_ raw: Any?) -> Int? {
        if let value = raw as? Int { return value }
        if let value = raw as? Double, value.isFinite {
            return Int(exactly: value.rounded(.towardZero)) ?? (value.sign == .minus ? Int.min : Int.max)
        }
        if let value = raw as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID() { return value.intValue }
        return nil
    }

    private static func int64Value(_ raw: Any?) -> Int64? {
        if let value = raw as? Int64 { return value }
        if let value = raw as? Int { return Int64(value) }
        if let value = raw as? Double, value.isFinite {
            return Int64(exactly: value.rounded(.towardZero)) ?? (value.sign == .minus ? Int64.min : Int64.max)
        }
        if let value = raw as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID() { return value.int64Value }
        return nil
    }

    static func encodeJSON(_ value: Any) -> String? {
        guard JSONSerialization.isValidJSONObject(value),
              let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes]) else {
            return nil
        }
        return String(decoding: data, as: UTF8.self)
    }
}
