import Foundation
import JavaScriptCore
import os

typealias DesktopPluginHostCall = @Sendable (String, String) async throws -> String

struct DesktopPluginInvocation: Sendable {
    var hostCall: DesktopPluginHostCall?
    var runID: String?
    var catalog: [DesktopObservabilityCatalogEntry]?
    enum Mode { case installed, candidate, exec }
    var mode: Mode = .installed
    // nil for standard tool calls, otherwise the plugin subagent's scoped history grant.
    var subagentHistoryAllowed: Bool?
    var historyPackageHash: String?
    var eventContextJSON: String?
    var eventRevision: Int?
    var isolated: Bool { mode != .installed }
}

extension DesktopPluginStore {
    nonisolated static let sandboxRestrictions = """
    (function() {
        for (const fn of [function(){}, async function(){}, function*(){}, async function*(){}]) {
            Object.defineProperty(Object.getPrototypeOf(fn), 'constructor', { value: undefined, configurable: false, writable: false });
        }
        for (const key of ['eval', 'Function']) Object.defineProperty(globalThis, key, { value: undefined, writable: false, configurable: false });
    })();
    """

    // MARK: Tool Dispatch (Agent Engine & Recipe Integration)

    nonisolated static func parseQualifiedToolName(_ name: String) -> (pluginID: String, toolName: String)? {
        guard name.hasPrefix("plugin__") else { return nil }
        let remainder = name.dropFirst("plugin__".count)
        guard let range = remainder.range(of: "__") else { return nil }
        let pluginID = String(remainder[..<range.lowerBound])
        let toolName = String(remainder[range.upperBound...])
        guard !pluginID.isEmpty, !toolName.isEmpty else { return nil }
        return (pluginID, toolName)
    }

    func toolEffect(for qualifiedName: String) -> DesktopToolEffect {
        guard let parsed = Self.parseQualifiedToolName(qualifiedName),
              let plugin = plugins.first(where: { $0.id == parsed.pluginID && $0.enabled }) else {
            return .sideEffect
        }
        if let dynamic = runtimeHosts[plugin.id]?.dynamicTools[parsed.toolName] {
            return dynamic.manifest.effect
        }
        guard let tool = plugin.manifest.tools.first(where: { $0.name == parsed.toolName }) else {
            return .sideEffect
        }
        return tool.effect
    }

    func executeTool(
        qualifiedName: String,
        argumentsJSON: String,
        workspaceDirectory: URL? = nil,
        runID: String? = nil,
        catalog: [DesktopObservabilityCatalogEntry]? = nil,
        hostCall: DesktopPluginHostCall? = nil,
        subagentHistoryAllowed: Bool? = nil,
        expectedHash: String? = nil
    ) async throws -> String {
        guard let parsed = Self.parseQualifiedToolName(qualifiedName) else {
            throw DesktopRuntimeError.message("无效的插件工具名称：\(qualifiedName)。")
        }
        guard let plugin = plugins.first(where: { $0.id == parsed.pluginID }) else {
            throw DesktopRuntimeError.message("插件 \(parsed.pluginID) 未安装。")
        }
        guard plugin.enabled else {
            throw DesktopRuntimeError.message("插件 \(plugin.manifest.name) 当前已停用，请先在设置 → 插件中启用。")
        }
        if let expectedHash, expectedHash != plugin.packageHash {
            throw DesktopBlockFailure("插件版本已变化，请重新确认。")
        }
        let dynamicTool = runtimeHosts[plugin.id]?.dynamicTools[parsed.toolName]?.manifest
        guard let tool = dynamicTool ?? plugin.manifest.tools.first(where: { $0.name == parsed.toolName }) else {
            throw DesktopRuntimeError.message("插件 \(plugin.manifest.name) 不包含工具 \(parsed.toolName)。")
        }

        if subagentHistoryAllowed != nil, plugin.isBuiltIn || tool.effect == .sideEffect || tool.effect == .idempotent {
            observability.recordEvent(kind: .plugin, target: plugin.id, outcome: "background_denied")
            throw DesktopRuntimeError.message("后台子代理不可执行审批工具。")
        }
        if plugin.manifest.isV3 {
            try requirePermission(plugin: plugin, permission: "agent.tools")
        }

        let argsData = argumentsJSON.data(using: .utf8) ?? Data("{}".utf8)
        let args = (try? JSONSerialization.jsonObject(with: argsData) as? [String: Any]) ?? [:]

        if !plugin.isBuiltIn,
           let issue = try DesktopPluginJSONSchema.decode(jsonString: tool.parametersJSON).validateJSONData(argsData).first {
            throw DesktopRuntimeError.message("插件工具 \(tool.name) 参数校验失败（\(issue)）。")
        }

        // Host-native calendar: no JavaScript can reach EventKit, so the host runs these tools itself.
        if plugin.id == DesktopAppleScheduleTools.pluginID {
            return try await DesktopAppleScheduleTools.perform(tool: tool.name, argumentsJSON: argumentsJSON,
                service: calendarService, now: referenceDateProvider())
        }

        // Built-in Feishu Suite (Calendar CalDAV + Bot Webhook/OpenAPI) handlers + JS execution
        if plugin.id == "feishu_calendar" {
            if hasFeishuRemoteCredentials && (tool.name == "list_events" || tool.name == "freebusy") {
                _ = try? await syncFeishuCalendar()
            }
            switch tool.name {
            case "create_event":
                return try await withIdempotencyLock(key: args["idempotency_key"] as? String) {
                    let isLocal = !hasFeishuRemoteCredentials
                    if let key = DesktopFeishuIdempotency.normalize(args["idempotency_key"] as? String),
                       let stored = DesktopFeishuIdempotency.read(key, isLocalDemo: isLocal, from: readPluginStorage(pluginID: "feishu_calendar")) {
                        return DesktopFeishuReplay.payload(from: stored, tool: "create_event")
                    }
                    let summary = (args["summary"] as? String) ?? ""
                    let startTime = (args["start_time"] as? String) ?? ""
                    let endTime = (args["end_time"] as? String) ?? ""
                    guard !summary.isEmpty, !startTime.isEmpty, !endTime.isEmpty else {
                        throw DesktopRuntimeError.message("create_event 需要提供非空的 summary、start_time 与 end_time。")
                    }
                    let location = (args["location"] as? String) ?? "飞书会议"
                    let attendees = (args["attendees"] as? [String]) ?? []
                    let notes = (args["notes"] as? String) ?? ""
                    let created = try await createCalendarEvent(
                        summary: summary,
                        startTime: startTime,
                        endTime: endTime,
                        location: location,
                        attendees: attendees,
                        notes: notes
                    )
                    let createOutput = try Self.encodeJSONObject([
                        "ok": true,
                        "plugin": "feishu_calendar",
                        "mode": created.source,
                        "event": [
                            "id": created.id,
                            "summary": created.summary,
                            "start_time": created.startTime,
                            "end_time": created.endTime,
                            "location": created.location,
                            "attendees": created.attendees,
                            "notes": created.notes,
                            "source": created.source
                        ],
                        "total_events": calendarEvents.count
                    ])
                    recordIdempotentWrite(
                        key: args["idempotency_key"] as? String,
                        result: createOutput,
                        target: created.id,
                        isLocalDemo: created.source == "local"
                    )
                    return createOutput
                }

            case "bot_send_message":
                return try await withIdempotencyLock(key: args["idempotency_key"] as? String) {
                    let receiveID = (args["receive_id"] as? String) ?? ""
                    let isLocal = !isFeishuBotMessageRemote(receiveID: receiveID)
                    if let key = DesktopFeishuIdempotency.normalize(args["idempotency_key"] as? String),
                       let stored = DesktopFeishuIdempotency.read(key, isLocalDemo: isLocal, from: readPluginStorage(pluginID: "feishu_calendar")) {
                        return DesktopFeishuReplay.payload(from: stored, tool: "bot_send_message")
                    }
                    let title = (args["title"] as? String) ?? "Amber 智能体通知"
                    let content = (args["content"] as? String) ?? ""
                    let msgType = (args["msg_type"] as? String) ?? "interactive"
                    let activity = try await sendFeishuBotMessage(
                        title: title,
                        content: content,
                        msgType: msgType,
                        receiveID: receiveID
                    )
                    let sendOutput = try Self.encodeJSONObject([
                        "ok": true,
                        "plugin": "feishu_calendar",
                        "channel": activity.channel,
                        "message_id": activity.id,
                        "title": activity.title,
                        "target": activity.target
                    ])
                    recordIdempotentWrite(
                        key: args["idempotency_key"] as? String,
                        result: sendOutput,
                        target: activity.target,
                        isLocalDemo: activity.channel == "local"
                    )
                    return sendOutput
                }

            case "bot_fetch_chat_history":
                let chatID = (args["chat_id"] as? String) ?? ""
                let limit = (args["limit"] as? Int) ?? 15
                let (messages, activity) = try await fetchFeishuChatHistory(chatID: chatID, limit: limit)
                return try Self.encodeJSONObject([
                    "ok": true,
                    "plugin": "feishu_calendar",
                    "channel": activity.channel,
                    "chat_id": activity.target,
                    "count": messages.count,
                    "messages": messages
                ])

            case "bot_read_doc":
                let docInput = (args["document"] as? String) ?? ""
                let (docID, title, content, activity) = try await readFeishuDocument(documentInput: docInput)
                return try Self.encodeJSONObject([
                    "ok": true,
                    "plugin": "feishu_calendar",
                    "channel": activity.channel,
                    "document_id": docID,
                    "title": title,
                    "content": content,
                    "url": activity.documentURL ?? ""
                ])

            case "bot_create_doc":
                return try await withIdempotencyLock(key: args["idempotency_key"] as? String) {
                    let isLocal = !computeHasFeishuOpenAPICredentials()
                    if let key = DesktopFeishuIdempotency.normalize(args["idempotency_key"] as? String),
                       let stored = DesktopFeishuIdempotency.read(key, isLocalDemo: isLocal, from: readPluginStorage(pluginID: "feishu_calendar")) {
                        return DesktopFeishuReplay.payload(from: stored, tool: tool.name)
                    }
                    let title = (args["title"] as? String) ?? ""
                    let content = (args["content"] as? String) ?? ""
                    let folderToken = (args["folder_token"] as? String) ?? ""
                    let activity = try await createFeishuDocument(title: title, content: content, folderToken: folderToken)
                    let docOutput = try Self.encodeJSONObject([
                        "ok": true,
                        "plugin": "feishu_calendar",
                        "channel": activity.channel,
                        "document_id": activity.target,
                        "title": activity.title,
                        "url": activity.documentURL ?? ""
                    ])
                    recordIdempotentWrite(
                        key: args["idempotency_key"] as? String,
                        result: docOutput,
                        target: activity.target,
                        isLocalDemo: activity.channel == "local"
                    )
                    return docOutput
                }

            default:
                break
            }
        }

        // The meeting closeout: one call that writes the minutes document and then the group receipt under
        // deterministic keys, so re-running the loop after a review cannot double-post either of them.
        if plugin.id == "feishu_calendar", tool.name == "meeting_closeout" {
            return try await feishuMeetingCloseout(arguments: args)
        }

        let invocation = DesktopPluginInvocation(hostCall: hostCall, runID: runID, catalog: catalog, subagentHistoryAllowed: subagentHistoryAllowed)
        if plugin.manifest.isV3 {
            let host = ensureRuntimeHost(for: plugin)
            let result = try await host.invokeTool(
                plugin: plugin,
                tool: tool,
                arguments: args,
                workspaceDirectory: workspaceDirectory ?? self.workspaceDirectory,
                invocation: invocation
            )
            try tool.validateOutput(result)
            return result
        }

        return try await evaluateJSTool(
            plugin: plugin,
            tool: tool,
            argumentsData: argsData,
            workspaceDirectory: workspaceDirectory,
            invocation: invocation
        )
    }

    /// Writes the minutes document and the group receipt for one meeting.
    /// Keys default to `meeting:<date>:<receive_id>:<title>:<minutes_digest>` so the same meeting loop is idempotent
    /// without the model having to invent a key; an explicit `idempotency_key` overrides both.
    func feishuMeetingCloseout(arguments: [String: Any]) async throws -> String {
        let title = ((arguments["title"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let minutes = ((arguments["minutes"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, !minutes.isEmpty else {
            throw DesktopRuntimeError.message("meeting_closeout 需要非空的 title 与 minutes。")
        }
        let day = Self.dateFormatter.string(from: referenceDateProvider())
        let rawReceiveID = ((arguments["receive_id"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let defaultReceiveID = settingValue(pluginID: "feishu_calendar", key: "default_receive_id")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedReceiveID = rawReceiveID.isEmpty ? defaultReceiveID : rawReceiveID
        let receiveSegment = resolvedReceiveID.isEmpty ? "default" : String(resolvedReceiveID.prefix(24))
        let minutesDigest = DesktopFeishuIdempotency.shortDigest(minutes)
        let defaultBase = "meeting:\(day):\(receiveSegment):\(String(title.prefix(32))):\(minutesDigest)"
        let base = DesktopFeishuIdempotency.normalize(arguments["idempotency_key"] as? String) ?? defaultBase

        return try await withIdempotencyLock(key: base) {
            let docIsLocal = !computeHasFeishuOpenAPICredentials()
            var document: [String: Any]
            var documentReplayed = false
            if let stored = DesktopFeishuIdempotency.read(base + ":doc", isLocalDemo: docIsLocal,
                                                          from: readPluginStorage(pluginID: "feishu_calendar")) {
                documentReplayed = true
                document = (try? JSONSerialization.jsonObject(with: Data(stored.result.utf8)) as? [String: Any]) ?? [:]
            } else {
                let activity = try await createFeishuDocument(title: title, content: minutes)
                document = ["ok": true, "document_id": activity.target, "title": activity.title,
                            "url": activity.documentURL ?? "", "channel": activity.channel]
                recordIdempotentWrite(key: base + ":doc",
                    result: try Self.encodeJSONObject(document), target: activity.target,
                    isLocalDemo: activity.channel == "local")
            }

            // The receipt only ships once the document exists, so the group never gets a dead link.
            // Re-read storage after the document write so we never inspect a stale pre-await snapshot.
            let documentURL = (document["url"] as? String) ?? ""
            let receiptBody = ((arguments["receipt"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines))
                .flatMap { $0.isEmpty ? nil : $0 }
                ?? "纪要已归档：\(title)\n\(documentURL.isEmpty ? "" : documentURL)"
            let receiptIsLocal = !isFeishuBotMessageRemote(receiveID: rawReceiveID)
            var receipt: [String: Any]
            var receiptReplayed = false
            if let stored = DesktopFeishuIdempotency.read(base + ":receipt", isLocalDemo: receiptIsLocal,
                                                          from: readPluginStorage(pluginID: "feishu_calendar")) {
                receiptReplayed = true
                receipt = (try? JSONSerialization.jsonObject(with: Data(stored.result.utf8)) as? [String: Any]) ?? [:]
            } else if arguments["send_receipt"] as? Bool == false {
                receipt = ["ok": true, "skipped": true]
            } else {
                let activity = try await sendFeishuBotMessage(title: "会后回执 · \(title)", content: receiptBody,
                    msgType: "interactive", receiveID: rawReceiveID)
                receipt = ["ok": true, "message_id": activity.id, "title": activity.title, "target": activity.target]
                recordIdempotentWrite(key: base + ":receipt",
                    result: try Self.encodeJSONObject(receipt), target: activity.target,
                    isLocalDemo: activity.channel == "local")
            }

            // Keep flat fields for v1 Recipe bindings and nested objects for the transcript card.
            return try Self.encodeJSONObject([
                "ok": true,
                "plugin": "feishu_calendar",
                "idempotency_key": base,
                "document": document,
                "receipt": receipt,
                "document_id": document["document_id"] ?? "",
                "url": document["url"] ?? "",
                "message_id": receipt["message_id"] ?? "",
                "replayed": documentReplayed && receiptReplayed,
                "document_replayed": documentReplayed,
                "receipt_replayed": receiptReplayed
            ])
        }
    }

    func isFeishuBotMessageRemote(receiveID: String) -> Bool {
        let cleanTarget = receiveID.trimmingCharacters(in: .whitespacesAndNewlines)
        let webhookURL = settingValue(pluginID: "feishu_calendar", key: "bot_webhook_url")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (!webhookURL.isEmpty && cleanTarget.isEmpty) || computeHasFeishuOpenAPICredentials()
    }

    func withIdempotencyLock<T>(key rawKey: String?, operation: () async throws -> T) async rethrows -> T {
        guard let key = DesktopFeishuIdempotency.normalize(rawKey) else {
            return try await operation()
        }
        while inFlightIdempotencyWaiters[key] != nil {
            await withCheckedContinuation { continuation in
                inFlightIdempotencyWaiters[key, default: []].append(continuation)
            }
        }
        inFlightIdempotencyWaiters[key] = []
        defer {
            let waiters = inFlightIdempotencyWaiters.removeValue(forKey: key) ?? []
            for waiter in waiters {
                waiter.resume()
            }
        }
        return try await operation()
    }

    /// Remembers a confirmed write under the caller's key so the same meeting loop cannot post twice.
    func recordIdempotentWrite(key rawKey: String?, result: String, target: String, isLocalDemo: Bool = false) {
        guard let key = DesktopFeishuIdempotency.normalize(rawKey) else { return }
        var storage = readPluginStorage(pluginID: "feishu_calendar")
        DesktopFeishuIdempotency.write(.init(key: key, result: result, target: target,
            recordedAt: Self.dateTimeFormatter.string(from: referenceDateProvider())),
            isLocalDemo: isLocalDemo, into: &storage)
        writePluginStorage(pluginID: "feishu_calendar", storage: storage)
    }

    // JavaScriptCore calls this synchronously on its worker queue. The executor owns
    // authorization and runs asynchronously, so the main actor never waits on JS.
    private final class HostResult: @unchecked Sendable {
        var value: Result<String, Error>?
    }
    // One synchronous callback can be active per JS context, including while waiting for approval.
    typealias HostCallState = OSAllocatedUnfairLock<(cancelled: Bool, task: Task<Void, Never>?)>

    nonisolated private static func nestedCall(
        _ name: String, arguments: String, tool: DesktopPluginToolManifest, plugin: DesktopInstalledPlugin,
        invocation: DesktopPluginInvocation, workspace: URL, deadline: DispatchTime, state: HostCallState
    ) throws -> String {
        // The executor resolves the live catalog on every call. Explicit host_tools narrow it.
        guard (invocation.mode == .exec && tool.hostTools.isEmpty) || tool.hostTools.contains(name) else {
            throw DesktopBlockFailure("主机工具未声明：\(name)。")
        }
        guard let call = invocation.hostCall, DispatchTime.now() < deadline,
              var args = try JSONSerialization.jsonObject(with: Data(arguments.utf8)) as? [String: Any] else {
            throw DesktopRuntimeError.message("主机工具不可用、参数无效或调用已超时。")
        }
        let grants = plugin.manifest.capabilities
        switch name {
        case "tool_search", "tools_list", "get_time_info", "plugins_list", "plugin_sdk": break
        case "workspace_file_list" where invocation.mode != .candidate && grants.workspaceReadPrefixes.contains("/workspace"): break
        case "workspace_file_read", "workspace_file_write":
            guard invocation.mode != .candidate, let raw = args["path"] as? String else {
                throw DesktopBlockFailure("缺少工作区路径或试运行不允许访问文件。")
            }
            let write = name == "workspace_file_write"
            let path = raw.hasPrefix("/workspace/") ? String(raw.dropFirst("/workspace/".count)) : raw
            let prefixes = (write ? grants.workspaceWritePrefixes : grants.workspaceReadPrefixes).map {
                $0 == "/workspace" ? "*" : ($0.hasPrefix("/workspace/") ? String($0.dropFirst("/workspace/".count)) : $0)
            }
            do {
                _ = try resolveAuthorizedWorkspaceFileURL(rootDirectory: workspace, relativePath: path,
                                                           allowedPrefixes: prefixes, createParents: false)
            } catch { throw DesktopBlockFailure(error.localizedDescription) }
            args["path"] = path
        case _ where invocation.mode == .exec: break
        case _ where invocation.mode == .installed && name.hasPrefix("recipe__"): break
        default:
            throw DesktopBlockFailure("插件不允许调用该主机工具。")
        }
        return try blockingHostCall(call, name: name, input: encodeJSONObject(args), deadline: deadline, state: state)
    }

    nonisolated static func blockingHostCall(_ call: @escaping DesktopPluginHostCall, name: String,
                                             input: String, deadline: DispatchTime,
                                             state: HostCallState = .init(initialState: (false, nil))) throws -> String {
        guard !Thread.isMainThread, DispatchTime.now() < deadline else {
            throw DesktopRuntimeError.message("只能在后台脚本运行期间调用主机工具。")
        }
        let box = HostResult()
        let done = DispatchSemaphore(value: 0)
        let task = try state.withLock { current in
            guard !current.cancelled else { throw CancellationError() }
            let task = Task.detached(priority: .userInitiated) {
                do {
                    try Task.checkCancellation()
                    box.value = .success(try await call(name, input))
                } catch { box.value = .failure(error) }
                done.signal()
            }
            current.task = task
            return task
        }
        defer { state.withLock { $0.task = nil } }
        guard done.wait(timeout: deadline) == .success, let value = box.value else {
            task.cancel()
            throw DesktopBlockFailure("主机工具执行超时。", kind: .unknown)
        }
        return try value.get()
    }

    private final class SandboxHTTPBox: @unchecked Sendable {
        var result: Result<DesktopPluginHTTPResponse, Error>?
    }

    nonisolated static func performSynchronousHTTPRequest(
        request: URLRequest,
        host: String,
        transport: any DesktopPluginHTTPTransport,
        allowedDomains: [String] = [],
        timeoutSeconds: TimeInterval = 20
    ) throws -> String {
        let box = SandboxHTTPBox()
        let semaphore = DispatchSemaphore(value: 0)
        let capturedRequest = request
        let domains = allowedDomains.isEmpty ? [host] : allowedDomains
        let work = Task.detached(priority: .userInitiated) {
            do {
                let response = try await transport.sendWithHeaders(request: capturedRequest, allowedDomains: domains)
                box.result = .success(response)
            } catch {
                box.result = .failure(error)
            }
            semaphore.signal()
        }
        let waitDuration = min(max(timeoutSeconds, 1.0), 20.0) + 2.0
        if semaphore.wait(timeout: .now() + waitDuration) == .timedOut {
            work.cancel()
            throw DesktopRuntimeError.message("外部请求超时（\(Int(timeoutSeconds)) 秒）：\(host)")
        }
        switch box.result {
        case .success(let response):
            return try pluginHTTPPayload(response, host: host)
        case .failure(let error):
            throw error
        case .none:
            throw DesktopRuntimeError.message("外部请求未返回结果：\(host)")
        }
    }

    nonisolated static func resolveAuthorizedWorkspaceFileURL(
        rootDirectory: URL,
        relativePath: String,
        allowedPrefixes: [String],
        createParents: Bool
    ) throws -> URL {
        let trimmed = relativePath.trimmingCharacters(in: .whitespacesAndNewlines)
        let components = trimmed.split(separator: "/", omittingEmptySubsequences: false)
        guard !trimmed.isEmpty,
              !trimmed.hasPrefix("/"),
              !trimmed.contains("\\"),
              !trimmed.contains("\0"),
              components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
            throw DesktopRuntimeError.message("工作区文件路径无效或包含越界访问：\(relativePath)")
        }

        let normalizedPath = components.joined(separator: "/")
        let normalizedPrefixes = allowedPrefixes.compactMap { raw -> String? in
            let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            return clean.isEmpty ? nil : clean
        }
        let isAuthorized = normalizedPrefixes.contains { prefix in
            prefix == "*" || normalizedPath == prefix || normalizedPath.hasPrefix(prefix + "/")
        }
        guard isAuthorized else {
            throw DesktopRuntimeError.message("插件未授权访问工作区路径 \(normalizedPath)（允许前缀：\(allowedPrefixes.joined(separator: ", "))）。")
        }

        let manager = FileManager.default
        if let kind = try? manager.attributesOfItem(atPath: rootDirectory.path)[.type],
           kind as? FileAttributeType == .typeSymbolicLink {
            throw DesktopRuntimeError.message("工作区路径不能包含符号链接。")
        }
        let standardizedRoot = rootDirectory.deletingLastPathComponent().standardizedFileURL.resolvingSymlinksInPath()
            .appendingPathComponent(rootDirectory.lastPathComponent, isDirectory: true)
        if createParents {
            try manager.createDirectory(at: standardizedRoot, withIntermediateDirectories: true)
        }

        var url = standardizedRoot
        for component in components {
            url.appendPathComponent(String(component))
            if let kind = try? manager.attributesOfItem(atPath: url.path)[.type],
               kind as? FileAttributeType == .typeSymbolicLink {
                throw DesktopRuntimeError.message("工作区路径不能包含符号链接：\(relativePath)")
            }
        }
        guard url.standardizedFileURL.path.hasPrefix(standardizedRoot.path + "/") else {
            throw DesktopRuntimeError.message("文件路径越出了当前会话工作区：\(relativePath)")
        }
        if createParents {
            try manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        }
        return url
    }

    // Reuse the same isolated JS runtime without installing a package or using plugin KV.
    func executeJavaScript(code: String, hostTools: [String], timeoutMs: Int, workspaceDirectory: URL,
                           runID: String, catalog: [DesktopObservabilityCatalogEntry], inputsJSON: String = "{}",
                           hostCall: @escaping DesktopPluginHostCall) async throws -> String {
        let arguments = Data(inputsJSON.utf8)
        guard try JSONSerialization.jsonObject(with: arguments) is [String: Any] else {
            throw DesktopRuntimeError.message("JavaScript 脚本输入须为 JSON 对象。")
        }
        var tool = DesktopPluginToolManifest(name: "exec", description: "", entry: "__amberExec", parametersJSON: #"{"type":"object"}"#)
        tool.hostTools = hostTools
        tool.timeoutMs = timeoutMs
        let manifest = DesktopPluginManifest(id: "exec", name: "JavaScript", version: "1", description: "",
            capabilities: .init(workspaceReadPrefixes: ["/workspace"], workspaceWritePrefixes: ["/workspace"]), tools: [tool])
        let program = DesktopInstalledPlugin(manifest: manifest, scriptSource: "function __amberExec(input) {\n\(code)\n}",
                                            enabled: true, isBuiltIn: false)
        return try await evaluateJSTool(plugin: program, tool: tool, argumentsData: arguments, workspaceDirectory: workspaceDirectory,
            invocation: .init(hostCall: hostCall, runID: runID, catalog: catalog, mode: .exec))
    }

    func evaluateJSTool(
        plugin: DesktopInstalledPlugin,
        tool: DesktopPluginToolManifest,
        argumentsData: Data,
        workspaceDirectory: URL?,
        invocation: DesktopPluginInvocation
    ) async throws -> String {
        let isEvent = invocation.eventContextJSON != nil
        let canStore = !isEvent || invocation.isolated || hasPermission(plugin: plugin, permission: "storage")
        let canReadSettings = !isEvent || hasPermission(plugin: plugin, permission: "settings")
        let canReadWorkspace = invocation.subagentHistoryAllowed == nil && (!isEvent || hasPermission(plugin: plugin, permission: "workspace.read"))
        let initialStorage = invocation.isolated || !canStore ? [:] : readPluginStorage(pluginID: plugin.id)
        var settingsMap: [String: String] = [:]
        for field in plugin.manifest.settingsSchema where !invocation.isolated && canReadSettings && field.kind != .secret {
            settingsMap[field.key] = settingValue(pluginID: plugin.id, key: field.key)
        }
        settingsMap["today"] = Self.dateFormatter.string(from: referenceDateProvider())
        settingsMap["mode"] = (plugin.id == "feishu_calendar" && hasFeishuRemoteCredentials) ? "feishu" : "local"
        let frozenSettingsMap = settingsMap
        let transport = self.httpTransport
        let targetWorkspaceDir = workspaceDirectory ?? self.workspaceDirectory
        let hostCatalogSnapshot = self.hostCatalogJSON(invocation.catalog)
        let hostPluginsSnapshot = self.hostPluginsJSON()
        let observabilityStore = self.observability
        let capturedRunID = invocation.runID
        let historyReader = invocation.subagentHistoryAllowed == false ? nil : historyCall(for: plugin, hash: invocation.historyPackageHash)

        let timeout = isEvent ? tool.timeoutMs : min(30_000, max(1_000, tool.timeoutMs))
        let domains = plugin.manifest.capabilities.networkDomains.filter {
            !isEvent || hasPermission(plugin: plugin, permission: "http:" + $0)
        }.map { $0.lowercased() }
        // The watchdog can release the scheduler before JavaScriptCore leaves a synchronous call.
        // Keep a timed-out worker reserved until its actual exit, even if the next tick has arrived.
        let workerKey = plugin.id + ":" + tool.name
        let workers = isEvent && !invocation.isolated ? eventWorkers : nil
        if workers?.withLock({ $0.insert(workerKey).inserted }) == false {
            throw DesktopRuntimeError.message("上次脚本超时，尚未退出。")
        }
        let deadline = DispatchTime.now() + .milliseconds(timeout)
        let stream = AsyncThrowingStream<(String, [String: String], Bool, [String]), Error> { continuation in
            let hostCallState = HostCallState(initialState: (false, nil))
            let watchdog = Task {
                do { try await Task.sleep(for: .milliseconds(timeout)) } catch { return }
                continuation.finish(throwing: DesktopBlockFailure("插件工具执行超时。", kind: .unknown))
            }
            continuation.onTermination = { _ in
                watchdog.cancel()
                let active = hostCallState.withLock { state in
                    state.cancelled = true
                    return state.task
                }
                active?.cancel()
            }
            DispatchQueue.global(qos: .userInitiated).async {
                defer { _ = workers?.withLock { $0.remove(workerKey) } }
                guard let context = JSContext() else {
                    continuation.finish(throwing: DesktopRuntimeError.message("无法初始化插件 JavaScript 沙箱。"))
                    return
                }
                var jsException: String?
                context.exceptionHandler = { _, exception in
                    jsException = exception?.toString() ?? "未知脚本错误"
                }

                var currentStorage = initialStorage
                var storageMutated = false
                let arguments = (try? JSONSerialization.jsonObject(with: argumentsData) as? [String: Any]) ?? [:]
                if invocation.mode == .exec {
                    context.setObject(arguments, forKeyedSubscript: "inputs" as NSString)
                }

                let getSettingBlock: @convention(block) (String) -> String = { key in
                    frozenSettingsMap[key] ?? ""
                }
                func storageAllowed() -> Bool {
                    if !canStore, let ctx = JSContext.current() {
                        ctx.exception = JSValue(newErrorFromMessage: "未授权 storage", in: ctx)
                    }
                    return canStore
                }
                let getStorageBlock: @convention(block) (String) -> String = { key in
                    guard storageAllowed() else { return "" }
                    return currentStorage[key] ?? ""
                }
                let setStorageBlock: @convention(block) (String, String) -> Void = { key, value in
                    guard storageAllowed() else { return }
                    currentStorage[key] = value
                    storageMutated = true
                }
                let kvGetBlock: @convention(block) (String) -> JSValue? = { key in
                    guard storageAllowed() else { return nil }
                    guard let ctx = JSContext.current() else { return nil }
                    guard !key.isEmpty, let raw = currentStorage[key] else {
                        return JSValue(nullIn: ctx)
                    }
                    return JSValue(object: raw, in: ctx)
                }
                let kvSetBlock: @convention(block) (String, String) -> String = { key, jsonValue in
                    guard storageAllowed() else { return "" }
                    guard !key.isEmpty else {
                        return "__AMBER_ERR__:storage.set: key must be a non-empty string"
                    }
                    var candidate = currentStorage
                    candidate[key] = jsonValue
                    let encoder = JSONEncoder()
                    encoder.outputFormatting = [.sortedKeys]
                    guard let encoded = try? encoder.encode(candidate),
                          encoded.count <= DesktopPluginStore.maxKVStorageBytes else {
                        return "__AMBER_ERR__:storage.set: quota exceeded (max 1 MiB)"
                    }
                    currentStorage = candidate
                    storageMutated = true
                    return "ok"
                }
                let kvDeleteBlock: @convention(block) (String) -> Bool = { key in
                    guard storageAllowed() else { return false }
                    guard !key.isEmpty else { return false }
                    let existed = currentStorage.removeValue(forKey: key) != nil
                    if existed { storageMutated = true }
                    return existed
                }
                let kvKeysBlock: @convention(block) () -> [String] = {
                    guard storageAllowed() else { return [] }
                    return Array(currentStorage.keys).sorted()
                }
                let httpFetchBlock: @convention(block) (String, String) -> String = { urlString, optionsJSON in
                    guard !invocation.isolated, !watchdog.isCancelled, DispatchTime.now() < deadline else { return "__AMBER_ERR__:候选试运行或超时后禁止访问网络。" }
                    guard let url = URL(string: urlString),
                          url.scheme?.lowercased() == "https",
                          let host = url.host?.lowercased() else {
                        return "__AMBER_ERR__:插件仅允许访问 HTTPS 地址：\(urlString)"
                    }
                    let allowedDomains = domains
                    let permitted = allowedDomains.contains { allowed in
                        host == allowed || host.hasSuffix("." + allowed)
                    }
                    guard permitted else {
                        return "__AMBER_ERR__:插件 \(plugin.manifest.name) 未授权访问域名 \(host)（允许列表：\(allowedDomains.joined(separator: ", "))）。"
                    }

                    let optionsData = Data(optionsJSON.utf8)
                    let options = (try? JSONSerialization.jsonObject(with: optionsData) as? [String: Any]) ?? [:]
                    let method = ((options["method"] as? String) ?? "GET").uppercased()
                    if invocation.subagentHistoryAllowed != nil, tool.effect != .networkRead || !["GET", "HEAD"].contains(method) {
                        observabilityStore.recordEvent(kind: .plugin, target: plugin.id, outcome: "background_denied")
                        return "__AMBER_ERR__:子代理不可发送外部写请求"
                    }
                    let timeoutSec: TimeInterval
                    if let rawTimeoutMs = options["timeoutMs"] as? Double, rawTimeoutMs.isFinite {
                        timeoutSec = min(max(rawTimeoutMs / 1000.0, 1.0), 20.0)
                    } else if let rawTimeoutMs = options["timeoutMs"] as? Int {
                        timeoutSec = min(max(Double(rawTimeoutMs) / 1000.0, 1.0), 20.0)
                    } else {
                        timeoutSec = 20.0
                    }
                    var request = URLRequest(url: url)
                    request.httpMethod = method
                    let remaining = (Double(deadline.uptimeNanoseconds) - Double(DispatchTime.now().uptimeNanoseconds)) / 1e9
                    let budget = isEvent ? min(timeoutSec, remaining) : timeoutSec
                    guard budget > 0 else { return "__AMBER_ERR__:执行超时" }
                    request.timeoutInterval = budget
                    if let headers = options["headers"] as? [String: Any] {
                        for (k, v) in headers {
                            request.setValue(String(describing: v), forHTTPHeaderField: k)
                        }
                    }
                    if let bodyString = options["body"] as? String {
                        request.httpBody = Data(bodyString.utf8)
                    } else if let bodyObj = options["body"],
                              !(bodyObj is NSNull),
                              JSONSerialization.isValidJSONObject(bodyObj),
                              let data = try? JSONSerialization.data(withJSONObject: bodyObj) {
                        request.httpBody = data
                    }
                    do {
                        return try DesktopPluginStore.performSynchronousHTTPRequest(
                            request: request,
                            host: host,
                            transport: transport,
                            allowedDomains: allowedDomains,
                            timeoutSeconds: budget
                        )
                    } catch {
                        return "__AMBER_ERR__:\(error.localizedDescription)"
                    }
                }
                let hostQueryBlock: @convention(block) (String, String) -> String = { method, optionsJSON in
                    let opts = (optionsJSON.data(using: .utf8)
                        .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }) ?? [:]
                    switch method {
                    case "eventContext": return invocation.eventContextJSON ?? "null"
                    case "list_days", "read_range", "delta", "search":
                        guard !watchdog.isCancelled, let historyReader else { return "__AMBER_ERR__:未授权 history.read" }
                        do { return try Self.blockingHostCall(historyReader, name: method, input: optionsJSON, deadline: deadline, state: hostCallState) }
                        catch { return "__AMBER_ERR__:" + error.localizedDescription }
                    case "catalog":
                        return hostCatalogSnapshot
                    case "plugins":
                        return hostPluginsSnapshot
                    case "executionHistory":
                        return observabilityStore.executionHistoryJSON(currentRunID: capturedRunID, options: opts)
                    case "metrics":
                        return observabilityStore.metricsJSON(currentRunID: capturedRunID, options: opts)
                    case "events":
                        return observabilityStore.eventsJSON(options: opts)
                    default:
                        return "null"
                    }
                }
                let workspaceReadBlock: @convention(block) (String) -> String = { relativePath in
                    guard !invocation.isolated, canReadWorkspace else { return "__AMBER_ERR__:未获授权或候选试运行禁止读取工作区。" }
                    do {
                        let url = try DesktopPluginStore.resolveAuthorizedWorkspaceFileURL(
                            rootDirectory: targetWorkspaceDir,
                            relativePath: relativePath,
                            allowedPrefixes: plugin.manifest.capabilities.workspaceReadPrefixes,
                            createParents: false
                        )
                        guard (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else {
                            return "__AMBER_ERR__:工作区文件不存在或不是普通文件：\(relativePath)"
                        }
                        let data = try Data(contentsOf: url)
                        guard let text = String(data: data, encoding: .utf8) else {
                            return "__AMBER_ERR__:工作区文件不是有效的 UTF-8 文本：\(relativePath)"
                        }
                        return text
                    } catch {
                        return "__AMBER_ERR__:\(error.localizedDescription)"
                    }
                }
                let deny: @Sendable (String) -> String = { name in
                    observabilityStore.recordEvent(kind: .plugin, target: plugin.id, outcome: "background_denied")
                    return "__AMBER_ERR__:后台禁止审批或写入工作区 (\(name))"
                }
                let workspaceWriteBlock: @convention(block) (String, String) -> String = { relativePath, content in
                    if isEvent || invocation.subagentHistoryAllowed != nil { return deny("workspace_file_write") }
                    guard !invocation.isolated, !watchdog.isCancelled, DispatchTime.now() < deadline else { return "__AMBER_ERR__:候选试运行或超时后禁止写入工作区。" }
                    guard tool.effect == .sideEffect || tool.effect == .idempotent else {
                        return "__AMBER_ERR__:只读工具（\(tool.name)，effect=\(tool.effect.rawValue)）禁止调用 amber.workspace.write 写入工作区文件；请将工具 effect 声明为 sideEffect 或 idempotent。"
                    }
                    do {
                        let url = try DesktopPluginStore.resolveAuthorizedWorkspaceFileURL(
                            rootDirectory: targetWorkspaceDir,
                            relativePath: relativePath,
                            allowedPrefixes: plugin.manifest.capabilities.workspaceWritePrefixes,
                            createParents: true
                        )
                        try Data(content.utf8).write(to: url, options: .atomic)
                        return "ok"
                    } catch {
                        return "__AMBER_ERR__:\(error.localizedDescription)"
                    }
                }

                context.setObject(getSettingBlock, forKeyedSubscript: "__amberGetSetting" as NSString)
                context.setObject(getStorageBlock, forKeyedSubscript: "__amberGetStorage" as NSString)
                context.setObject(setStorageBlock, forKeyedSubscript: "__amberSetStorage" as NSString)
                context.setObject(kvGetBlock, forKeyedSubscript: "__amberKVGet" as NSString)
                context.setObject(kvSetBlock, forKeyedSubscript: "__amberKVSet" as NSString)
                context.setObject(kvDeleteBlock, forKeyedSubscript: "__amberKVDelete" as NSString)
                context.setObject(kvKeysBlock, forKeyedSubscript: "__amberKVKeys" as NSString)
                context.setObject(httpFetchBlock, forKeyedSubscript: "__amberHttpFetch" as NSString)
                context.setObject(hostQueryBlock, forKeyedSubscript: "__amberHostQuery" as NSString)
                context.setObject(workspaceReadBlock, forKeyedSubscript: "__amberWorkspaceRead" as NSString)
                context.setObject(workspaceWriteBlock, forKeyedSubscript: "__amberWorkspaceWrite" as NSString)

                let invoke: @convention(block) (String, String) -> String = { name, args in
                    do {
                        guard !watchdog.isCancelled else { throw CancellationError() }
                        if invocation.subagentHistoryAllowed != nil { return deny(name) }
                        if isEvent {
                            guard tool.hostTools.contains(name) else { return deny(name) }
                            switch name {
                            case "plugin_sdk": return try Self.executePluginSDK()
                            case "plugins_list": return hostPluginsSnapshot
                            case "tools_list": return hostCatalogSnapshot
                            case "get_time_info": return try DesktopCurrentTime.toolOutputJSON()
                            default: return deny(name)
                            }
                        }
                        return try Self.nestedCall(name, arguments: args, tool: tool, plugin: plugin,
                            invocation: invocation, workspace: targetWorkspaceDir, deadline: deadline, state: hostCallState)
                    } catch {
                        if error is DesktopBlockFailure || error is CancellationError {
                            continuation.finish(throwing: error)
                        }
                        return "__AMBER_ERR__:\(error.localizedDescription)"
                    }
                }
                context.setObject(invoke, forKeyedSubscript: "__amberInvoke" as NSString)
                context.setObject(tool.hostTools, forKeyedSubscript: "__amberToolNames" as NSString)
                var logs: [String] = []
                let log: @convention(block) (String) -> Void = { line in
                    if logs.count < 100 { logs.append(String(line.prefix(1000))) }
                }
                context.setObject(log, forKeyedSubscript: "__amberLog" as NSString)
                let bootstrap = """
                globalThis.console = Object.freeze({
                    log: (...args) => __amberLog(args.join(" ")),
                    warn: (...args) => __amberLog("[WARN] " + args.join(" ")),
                    error: (...args) => __amberLog("[ERROR] " + args.join(" "))
                });
                function __amberUnwrap(raw) {
                    if (typeof raw === 'string' && raw.indexOf('__AMBER_ERR__:') === 0) {
                        throw new Error(raw.slice('__AMBER_ERR__:'.length));
                    }
                    return raw;
                }
                const amber = Object.freeze({
                    call: ((invoke, stringify, parse) => (name, args) => {
                        const value = __amberUnwrap(invoke(String(name), stringify(args ?? {})));
                        try { return parse(value); } catch (_) { return value; }
                    })(globalThis.__amberInvoke, JSON.stringify, JSON.parse),
                    settings: Object.freeze({
                        get: function(key) { return __amberGetSetting(String(key)); }
                    }),
                    storage: Object.freeze({
                        get: function(key) { return __amberGetStorage(String(key)); },
                        set: function(key, val) { __amberSetStorage(String(key), typeof val === 'string' ? val : JSON.stringify(val)); }
                    }),
                    http: Object.freeze({
                        fetch: function(url, options) {
                            const raw = __amberUnwrap(__amberHttpFetch(String(url), options == null ? '{}' : JSON.stringify(options)));
                            return JSON.parse(raw);
                        }
                    }),
                    workspace: Object.freeze({
                        read: function(path) {
                            return __amberUnwrap(__amberWorkspaceRead(String(path)));
                        },
                        write: function(path, content) {
                            __amberUnwrap(__amberWorkspaceWrite(String(path), typeof content === 'string' ? content : JSON.stringify(content)));
                            return true;
                        }
                    })
                });
                (function() {
                    const stringify = JSON.stringify;
                    const parse = JSON.parse;
                    const tools = Object.create(null);
                    for (const name of globalThis.__amberToolNames) {
                        tools[name] = args => amber.call(name, args);
                    }
                    Object.defineProperty(globalThis, 'tools', { value: Object.freeze(tools) });
                    const kvGet = globalThis.__amberKVGet;
                    const kvSet = globalThis.__amberKVSet;
                    const kvDelete = globalThis.__amberKVDelete;
                    const kvKeys = globalThis.__amberKVKeys;
                    const nativeFetch = globalThis.__amberHttpFetch;
                    const hostQuery = globalThis.__amberHostQuery;
                    const deepFreeze = function(value) {
                        if (value !== null && typeof value === 'object') {
                            Object.keys(value).forEach(function(k) { deepFreeze(value[k]); });
                            Object.freeze(value);
                        }
                        return value;
                    };
                    Object.defineProperty(globalThis, 'storage', {
                        value: Object.freeze({
                            get: function(key) {
                                if (typeof key !== 'string' || !key) { return null; }
                                const raw = kvGet(key);
                                if (raw === null || raw === undefined) { return null; }
                                try { return parse(raw); } catch (e) { return raw; }
                            },
                            set: function(key, value) {
                                if (typeof key !== 'string' || !key) {
                                    throw new Error('storage.set: key must be a non-empty string');
                                }
                                const json = stringify(value);
                                if (typeof json !== 'string') {
                                    throw new Error('storage.set: value must be JSON-serializable');
                                }
                                __amberUnwrap(kvSet(key, json));
                            },
                            delete: function(key) {
                                if (typeof key !== 'string' || !key) { return false; }
                                return Boolean(kvDelete(key));
                            },
                            keys: function() {
                                return Array.from(kvKeys() || []);
                            }
                        }),
                        writable: false,
                        configurable: false,
                        enumerable: true
                    });
                    Object.defineProperty(globalThis, 'http', {
                        value: Object.freeze({
                            fetch: function(url, options) {
                                if (typeof url !== 'string' || !url.trim()) {
                                    throw new Error('http.fetch: url must be a non-empty string');
                                }
                                const opts = options && typeof options === 'object' ? stringify(options) : '{}';
                                return parse(__amberUnwrap(nativeFetch(url, opts)));
                            }
                        }),
                        writable: false,
                        configurable: false,
                        enumerable: true
                    });
                    Object.defineProperty(globalThis, 'host', {
                        value: Object.freeze({
                            history: Object.freeze(Object.fromEntries(['list_days','read_range','delta','search'].map(
                                name => [name, (opts = {}) => deepFreeze(parse(__amberUnwrap(hostQuery(name, stringify(opts)))))]
                            ))),
                            eventContext: function() {
                                return deepFreeze(parse(hostQuery('eventContext', '{}')));
                            },
                            catalog: function() {
                                return deepFreeze(parse(hostQuery('catalog', '{}')));
                            },
                            plugins: function() {
                                return deepFreeze(parse(hostQuery('plugins', '{}')));
                            },
                            executionHistory: function(options) {
                                const opts = options && typeof options === 'object' ? stringify(options) : '{}';
                                return deepFreeze(parse(hostQuery('executionHistory', opts)));
                            },
                            metrics: function(options) {
                                const opts = options && typeof options === 'object' ? stringify(options) : '{}';
                                return deepFreeze(parse(hostQuery('metrics', opts)));
                            },
                            events: function(options) {
                                const opts = options && typeof options === 'object' ? stringify(options) : '{}';
                                return deepFreeze(parse(hostQuery('events', opts)));
                            }
                        }),
                        writable: false,
                        configurable: false,
                        enumerable: true
                    });
                })();
                delete globalThis.__amberInvoke;
                delete globalThis.__amberToolNames;
                delete globalThis.__amberKVGet;
                delete globalThis.__amberKVSet;
                delete globalThis.__amberKVDelete;
                delete globalThis.__amberKVKeys;
                delete globalThis.__amberHostQuery;
                """
                context.evaluateScript(bootstrap)
                context.evaluateScript(Self.sandboxRestrictions)
                context.evaluateScript(plugin.scriptSource)
                if let jsException {
                    continuation.finish(throwing: DesktopRuntimeError.message("插件 \(plugin.manifest.name) 脚本加载失败：\(jsException)"))
                    return
                }

                guard let fn = context.objectForKeyedSubscript(tool.entry), !fn.isUndefined else {
                    continuation.finish(throwing: DesktopRuntimeError.message("插件 \(plugin.manifest.name) 缺少入口函数 \(tool.entry)。"))
                    return
                }
                var callArgs: [Any] = [arguments]
                if isEvent, let event = context.evaluateScript("host.eventContext()") { callArgs.append(event) }
                guard let resultValue = fn.call(withArguments: callArgs) else {
                    continuation.finish(throwing: DesktopRuntimeError.message("插件工具 \(tool.name) 未返回结果。"))
                    return
                }
                if let jsException {
                    continuation.finish(throwing: DesktopRuntimeError.message("插件工具 \(tool.name) 执行异常：\(jsException)"))
                    return
                }

                guard !resultValue.isObject || resultValue.forProperty("then")?.isObject != true else {
                    continuation.finish(throwing: DesktopRuntimeError.message("插件脚本必须同步返回 JSON。"))
                    return
                }
                let serialized: String
                if isEvent && resultValue.isUndefined {
                    serialized = "null"
                } else if let json = context.objectForKeyedSubscript("JSON")?
                    .objectForKeyedSubscript("stringify")?
                    .call(withArguments: [resultValue])?
                    .toString(),
                   json != "undefined" {
                    serialized = json
                } else {
                    continuation.finish(throwing: DesktopRuntimeError.message("插件返回值无法序列化为 JSON。"))
                    return
                }
                continuation.yield((serialized, currentStorage, storageMutated, logs))
                continuation.finish()
            }
        }
        var iterator = stream.makeAsyncIterator()
        guard let (jsonString, updatedStorage, storageMutated, logs) = try await iterator.next() else { throw CancellationError() }
        try Task.checkCancellation()
        if isEvent && DispatchTime.now() >= deadline { throw DesktopRuntimeError.message("插件执行超时。") }
        if invocation.subagentHistoryAllowed != nil,
           !plugins.contains(where: { $0.enabled && $0.id == plugin.id && $0.packageHash == plugin.packageHash }) {
            throw CancellationError()
        }
        if let revision = invocation.eventRevision, revision != eventRevisions[plugin.id + ":" + tool.name, default: 0] {
            throw CancellationError()
        }
        try tool.validateOutput(jsonString)
        if storageMutated && !invocation.isolated {
            // Other triggers or foreground tools may have committed different keys during the JS call.
            var merged = readPluginStorage(pluginID: plugin.id)
            for key in Set(initialStorage.keys).union(updatedStorage.keys) where initialStorage[key] != updatedStorage[key] {
                merged[key] = updatedStorage[key]
            }
            if isEvent, try JSONEncoder().encode(merged).count > Self.maxKVStorageBytes {
                throw DesktopRuntimeError.message("插件 storage 超过 1 MiB。")
            }
            writePluginStorage(pluginID: plugin.id, storage: merged)
            if plugin.id == "feishu_calendar" {
                loadCalendarEventsFromStorage()
                loadBotActivitiesFromStorage()
            }
            rebuildProjections()
        }

        if isEvent || invocation.mode == .exec || (tool.scriptPath != nil && !invocation.isolated) {
            let result = try JSONSerialization.jsonObject(with: Data(jsonString.utf8), options: .fragmentsAllowed)
            return try Self.encodeJSONObject(["ok": true, "result": result, "logs": logs])
        }
        return jsonString
    }

}
