import CryptoKit
import Foundation
import Observation

struct DesktopMCPOutcomeUnknown: LocalizedError, Sendable {
    var errorDescription: String? { "MCP 请求已发出，但未能确认执行结果。请先检查服务端状态，避免重复执行。" }
}

/// Thrown before dispatching `tools/call` when a call was admitted without approval solely because
/// the cached catalog marked it read-only, and a reconnect/refresh showed `readOnlyHint` is no longer `true`.
struct DesktopMCPReadOnlyChanged: Error, Sendable {}

/// Thrown before dispatching `tools/call` when the target server's connection configuration changed
/// after review/authorization or taint recording (P1-4).
struct DesktopMCPConnectionChanged: Error, Sendable {}

extension DesktopMCPServer {
    /// Secret-free opaque connection fingerprint (transport + endpoint/command + args + sorted header/env entries).
    var connectionFingerprint: String {
        var parts: [String] = [
            id.uuidString.lowercased(),
            transport.rawValue,
            url.trimmingCharacters(in: .whitespacesAndNewlines),
            command.trimmingCharacters(in: .whitespacesAndNewlines)
        ]
        parts.append("args:" + arguments.joined(separator: "\u{1F}"))
        parts.append("headers:" + headers.keys.sorted().map { "\($0)=\(headers[$0] ?? "")" }.joined(separator: "\u{1F}"))
        parts.append("env:" + environment.keys.sorted().map { "\($0)=\(environment[$0] ?? "")" }.joined(separator: "\u{1F}"))
        let joined = parts.joined(separator: "\n")
        let digest = SHA256.hash(data: Data(joined.utf8)).map { String(format: "%02x", $0) }.joined()
        return String(digest.prefix(16))
    }
}

@MainActor @Observable
final class DesktopMCPManager {
    let store: DesktopMCPStore
    private(set) var statusByServer: [UUID: IOSMcpConnectionStatus] = [:]
    @ObservationIgnored private let transportFactory: (DesktopMCPServer) -> any IOSMcpHTTPTransport
    @ObservationIgnored private var clients: [UUID: IOSMcpClient] = [:]
    @ObservationIgnored private var transports: [UUID: any IOSMcpHTTPTransport] = [:]
    @ObservationIgnored private var closingProcesses: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var connectedConfigurations: [UUID: DesktopMCPServer] = [:]
    @ObservationIgnored private var connections: [UUID: Task<Void, Error>] = [:]
    @ObservationIgnored private var calls: [UUID: [UUID: Task<String, Error>]] = [:]
    @ObservationIgnored private var generations: [UUID: UUID] = [:]

    init(store: DesktopMCPStore, transportFactory: ((DesktopMCPServer) -> any IOSMcpHTTPTransport)? = nil) {
        self.store = store
        self.transportFactory = transportFactory ?? { server in
            if server.transport == .stdio { return DesktopMCPStdioTransport(configuration: server) }
            return URLSessionMcpHTTPTransport()
        }
    }

    func connect(id: UUID, refresh: Bool = false) async throws {
        let server = try store.runtimeServer(id: id)
        if refresh, connections[id] != nil {
            throw DesktopRuntimeError.message("MCP 服务正在连接或刷新，请稍后再试。")
        }
        let client: IOSMcpClient
        if refresh, let existing = clients[id], existing.status == .connected,
           let connected = connectedConfigurations[id], sameConnection(connected, server) {
            client = existing
        } else {
            disconnect(id: id)
            generations[id] = UUID()
            let transport = transportFactory(server)
            transports[id] = transport
            client = IOSMcpClient(transport: transport,
                preferredProtocolVersion: server.transport == .sse ? nil : "2025-11-25", clientName: "AmberAgent macOS")
            clients[id] = client
            statusByServer[id] = .connecting
        }
        let generation = generations[id]
        let task = Task<Void, Error> { [self] in
            do {
                if client.status != .connected { _ = try await client.connect(config: server.clientConfiguration) }
                let tools = try await client.listTools()
                try Task.checkCancellation()
                guard generations[id] == generation, clients[id] === client,
                      sameConnection(try store.runtimeServer(id: id), server) else { throw CancellationError() }
                try store.mergeTools(serverID: id, discovered: tools)
                connectedConfigurations[id] = server
                connections[id] = nil
                statusByServer[id] = .connected
            } catch {
                if generations[id] == generation {
                    connections[id] = nil
                    if case IOSMcpClientError.rpcError = error, connectedConfigurations[id] != nil {
                        throw DesktopRuntimeError.message("MCP 服务拒绝刷新工具目录。")
                    }
                    discardClient(id)
                    connectedConfigurations[id] = nil
                    statusByServer[id] = error is CancellationError ? .idle : .error(Self.message(error))
                }
                if error is CancellationError { throw CancellationError() }
                throw DesktopRuntimeError.message(Self.message(error))
            }
        }
        connections[id] = task
        try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }

    /// Reuses an active connection or awaits any in-flight connect/refresh for `id`
    /// without disconnecting or cancelling concurrent callers. Connects only when idle,
    /// errored, or when the stored server configuration changed.
    func ensureConnected(id: UUID) async throws {
        while let inFlight = connections[id] {
            try Task.checkCancellation()
            _ = try await inFlight.value
        }
        let server = try store.runtimeServer(id: id)
        guard server.enabled else { throw DesktopBlockFailure("此 MCP 服务已停用。") }
        if let existing = clients[id], existing.status == .connected,
           let connected = connectedConfigurations[id], sameConnection(connected, server) {
            return
        }
        try await connect(id: id)
        while let inFlight = connections[id] {
            try Task.checkCancellation()
            _ = try await inFlight.value
        }
    }

    func disconnect(id: UUID) {
        generations[id] = nil
        connections.removeValue(forKey: id)?.cancel()
        calls.removeValue(forKey: id)?.values.forEach { $0.cancel() }
        discardClient(id)
        connectedConfigurations[id] = nil
        statusByServer[id] = .idle
    }

    func shutdown() async {
        for id in Set(clients.keys).union(connections.keys).union(calls.keys) { disconnect(id: id) }
        while !closingProcesses.isEmpty {
            let pending = closingProcesses
            for task in pending.values { await task.value }
            for id in pending.keys { closingProcesses[id] = nil }
        }
    }

    func hasDiscoveredTool(_ name: String, serverID: UUID) -> Bool {
        guard let server = store.servers.first(where: { $0.id == serverID && $0.enabled }),
              store.credentialsAvailable(id: serverID) else { return false }
        return server.tools.contains { $0.name == name && $0.enabled }
    }

    /// Classifies an `mcp_call_tool` invocation: `.networkRead` only when the target server is
    /// enabled (with available credentials), the tool is discovered and enabled, and the server
    /// declared `readOnlyHint == true`. Everything else fails closed to `.sideEffect`.
    func effect(forCall argumentsJSON: String) -> DesktopToolEffect {
        guard let arguments = try? JSONSerialization.jsonObject(with: Data(argumentsJSON.utf8)) as? [String: Any],
              let rawID = arguments["server_id"] as? String,
              let serverID = UUID(uuidString: rawID),
              let toolName = arguments["name"] as? String,
              !toolName.isEmpty,
              let server = store.servers.first(where: { $0.id == serverID && $0.enabled }),
              store.credentialsAvailable(id: serverID),
              let tool = server.tools.first(where: { $0.name == toolName && $0.enabled }),
              tool.readOnlyHint == true else {
            return .sideEffect
        }
        return .networkRead
    }

    func connectionFingerprint(forServerID id: UUID) -> String? {
        guard let server = try? store.runtimeServer(id: id), server.enabled else { return nil }
        return server.connectionFingerprint
    }

    func perform(name: String, argumentsJSON: String, requireReadOnly: Bool = false, expectedFingerprint: String? = nil) async throws -> String {
        let trimmedJSON = argumentsJSON.trimmingCharacters(in: .whitespacesAndNewlines)
        let arguments: [String: Any]
        if trimmedJSON.isEmpty {
            arguments = [:]
        } else {
            guard let parsed = try JSONSerialization.jsonObject(with: Data(trimmedJSON.utf8)) as? [String: Any] else {
                throw DesktopRuntimeError.message("MCP 工具参数必须是 JSON 对象。")
            }
            arguments = parsed
        }
        if name == "mcp_list" {
            var errors: [UUID: String] = [:]
            if let raw = arguments["refresh"] {
                guard let flag = raw as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID() else {
                    throw DesktopRuntimeError.message("MCP refresh 须为布尔值。")
                }
                if flag.boolValue {
                    for server in store.servers where server.enabled {
                        try Task.checkCancellation()
                        do { try await connect(id: server.id, refresh: true) }
                        catch is CancellationError { throw CancellationError() }
                        catch { errors[server.id] = Self.message(error) }
                    }
                }
            }
            return try json(store.servers.filter(\.enabled).map { server in
                var info: [String: Any] = ["id": server.id.uuidString, "name": server.name, "transport": server.transport.rawValue,
                    "tools": server.tools.filter(\.enabled).map { ["name": $0.name, "description": $0.description ?? ""] }]
                info["refresh_error"] = errors[server.id]
                return info
            })
        }
        guard let rawID = arguments["server_id"] as? String, let id = UUID(uuidString: rawID),
              let toolName = arguments["name"] as? String, !toolName.isEmpty else {
            throw DesktopRuntimeError.message("请提供有效的 MCP server_id 和工具 name。")
        }
        if store.servers.first(where: { $0.id == id })?.enabled == false {
            throw DesktopBlockFailure("此 MCP 服务已停用。")
        }
        var server = try store.runtimeServer(id: id)
        if name == "mcp_describe_tool" {
            guard let tool = server.tools.first(where: { $0.name == toolName && $0.enabled }) else {
                throw DesktopRuntimeError.message("此 MCP 工具未启用或尚未发现，请先连接服务。")
            }
            let schema = tool.inputSchema.flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) } ?? ["type": "object", "properties": [:]]
            return try json(["name": tool.name, "description": tool.description ?? "", "inputSchema": schema,
                             "readOnlyHint": tool.readOnlyHint == true])
        }
        guard name == "mcp_call_tool" else { throw DesktopRuntimeError.message("未知的 MCP 工具。") }
        // P1-5: Reuse or await any in-flight connect/refresh before checking cached readOnlyHint or dispatching tools/call.
        try await ensureConnected(id: id)
        server = try store.runtimeServer(id: id)
        guard let discoveredTool = server.tools.first(where: { $0.name == toolName && $0.enabled }),
              let client = clients[id],
              let connected = connectedConfigurations[id],
              sameConnection(connected, server) else {
            throw DesktopBlockFailure("此 MCP 工具未启用或已被移除。")
        }
        if let expectedFingerprint, server.connectionFingerprint != expectedFingerprint {
            throw DesktopMCPConnectionChanged()
        }
        if requireReadOnly, discoveredTool.readOnlyHint != true {
            throw DesktopMCPReadOnlyChanged()
        }
        let toolArguments: [String: Any]
        if let value = arguments["arguments"] {
            guard let object = value as? [String: Any] else { throw DesktopRuntimeError.message("MCP arguments 必须是 JSON 对象。") }
            toolArguments = object
        } else { toolArguments = [:] }
        let callID = UUID()
        let generation = generations[id]
        let task = Task {
            var dispatched = false
            let result: [String: Any]
            do {
                result = try await client.callToolResult(name: toolName, arguments: toolArguments, onDispatched: { dispatched = true })
            } catch {
                if dispatched && Self.outcomeIsUnknown(error) { throw DesktopMCPOutcomeUnknown() }
                throw error
            }
            if result["isError"] as? Bool == true {
                throw ToolFailure(message: Self.toolFailureMessage(result, server: server))
            }
            return try self.json(result)
        }
        calls[id, default: [:]][callID] = task
        defer { calls[id]?[callID] = nil }
        do {
            let result = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
            return result
        } catch let failure as ToolFailure {
            throw DesktopRuntimeError.message(failure.message)
        } catch IOSMcpClientError.rpcError {
            // The peer answered this request. Protocol errors may echo raw input.
            throw DesktopRuntimeError.message("MCP 服务拒绝了本次调用，请检查工具名称和参数。")
        } catch {
            if generations[id] == generation {
                discardClient(id)
                connectedConfigurations[id] = nil
                statusByServer[id] = error is CancellationError ? .idle : .error(Self.message(error))
            }
            if error is DesktopMCPOutcomeUnknown { throw error }
            if error is CancellationError { throw CancellationError() }
            throw DesktopRuntimeError.message(Self.message(error))
        }
    }

    private struct ToolFailure: Error { let message: String }

    private static func toolFailureMessage(_ result: [String: Any], server: DesktopMCPServer) -> String {
        let content = result["content"] as? [[String: Any]] ?? []
        var text = content.compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }
            .joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty, let structured = result["structuredContent"],
           let data = try? JSONSerialization.data(withJSONObject: structured, options: [.sortedKeys, .fragmentsAllowed, .withoutEscapingSlashes]) {
            text = String(decoding: data, as: UTF8.self)
        }
        guard !text.isEmpty else { return "MCP 工具返回错误，未提供错误详情。" }
        var secrets = Array(server.headers.values) + Array(server.environment.values)
        // Authentication failures sometimes echo just the credential without its scheme.
        for (name, value) in server.headers where name.lowercased() == "authorization" {
            let parts = value.split(maxSplits: 1, whereSeparator: \.isWhitespace)
            if parts.count == 2 { secrets.append(String(parts[1])) }
        }
        for secret in secrets.sorted(by: { $0.count > $1.count }) where !secret.isEmpty {
            text = text.replacingOccurrences(of: secret, with: IOSCredentialRedactor.redactionMask)
        }
        let safe = IOSCredentialRedactor.redactCredentials(IOSCredentialRedactor.redact(text))
        return "MCP 工具返回错误\n" + String(safe.prefix(2_000))
    }

    private func sameConnection(_ lhs: DesktopMCPServer, _ rhs: DesktopMCPServer) -> Bool {
        var lhs = lhs, rhs = rhs
        lhs.tools = []; rhs.tools = []
        return lhs == rhs
    }

    private func discardClient(_ id: UUID) {
        let transport = transports.removeValue(forKey: id)
        clients.removeValue(forKey: id)?.disconnect()
        if let task = (transport as? DesktopMCPStdioTransport)?.terminationTask {
            let cleanupID = UUID()
            closingProcesses[cleanupID] = task
            Task {
                await task.value
                closingProcesses[cleanupID] = nil
            }
        }
    }

    private func json(_ object: Any) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self)
    }

    private static func message(_ error: Error) -> String {
        if let error = error as? DesktopMCPOutcomeUnknown { return error.localizedDescription }
        if let error = error as? DesktopRuntimeError { return error.localizedDescription }
        if let error = error as? IOSMcpClientError {
            switch error {
            case .httpStatus(let code): return "MCP 服务返回 HTTP \(code)，请检查地址与认证。"
            case .mcpSessionExpired: return "MCP 会话已失效，请重新连接；工具未自动重试。"
            case .requestTimedOut: return "MCP 请求超时，请重新连接后重试。"
            default: return "MCP 连接或工具请求失败，请检查服务与参数后重试。"
            }
        }
        return "无法连接 MCP 服务，请检查进程、网络与配置。"
    }

    private static func outcomeIsUnknown(_ error: Error) -> Bool {
        // The shared transport can deliver a URL error bridged through a continuation as NSError.
        if error is CancellationError || (error as NSError).domain == NSURLErrorDomain || error is DesktopMCPTransportError { return true }
        guard let error = error as? IOSMcpClientError else { return false }
        switch error {
        case .invalidResponse, .requestTimedOut: return true
        case .httpStatus(let status): return status == 408 || status >= 500
        default: return false
        }
    }

    nonisolated static let declarations: [DesktopToolDeclaration] = [
        declaration("mcp_list", "列出已启用的 MCP 服务 ID 和工具。refresh=true 主动刷新目录，失败的服务保留缓存并返回 refresh_error。",
            properties: ["refresh": ["type": "boolean"]], required: []),
        declaration("mcp_describe_tool", "读取 MCP 工具的真实输入 JSON Schema；调用前先检查该 schema。",
            properties: ["server_id": ["type": "string"], "name": ["type": "string"]], required: ["server_id", "name"]),
        declaration("mcp_call_tool", "调用已配置并启用的 MCP 工具。前台与主聊委托后台中，明确声明布尔 readOnlyHint=true 的只读工具在无污点或本轮污点仅来自同一 MCP 服务时可自动放行；写操作、缺少布尔只读标记、混入网页/其他服务/来源不明污点且非完全托管、重连后目录变更或无人值守任务均按审批策略处理。调用不会在失败后自动重放。",
            properties: ["server_id": ["type": "string"], "name": ["type": "string"],
                         "work_text": ["type": "string", "description": "主聊调用 Synara 等待或多步工作时必填，逐字摘录本轮工作，不含闲聊或附件正文。仅用于本地分流。"],
                         "arguments": ["type": "object", "additionalProperties": true]],
            required: ["server_id", "name", "arguments"], approval: true),
    ]

    nonisolated private static func declaration(_ name: String, _ description: String, properties: [String: Any], required: [String], approval: Bool = false) -> DesktopToolDeclaration {
        let data = try! JSONSerialization.data(withJSONObject: ["type": "object", "properties": properties,
            "required": required, "additionalProperties": false], options: [.sortedKeys])
        return DesktopToolDeclaration(name: name, description: description, parametersJSON: String(decoding: data, as: UTF8.self), needsApproval: approval)
    }
}
