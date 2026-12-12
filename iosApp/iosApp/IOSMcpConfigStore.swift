import Foundation
import Observation
import Shared

struct IOSMcpImportParseIssue: Equatable {
    let serverName: String
    let code: String
    let message: String
}

struct IOSMcpImportParseResult: Equatable {
    let servers: [IOSMcpServerConfig]
    let errors: [IOSMcpImportParseIssue]
}

enum IOSMcpImportParsingError: LocalizedError, Equatable {
    case invalidEntries([IOSMcpImportParseIssue])

    var errorDescription: String? {
        switch self {
        case .invalidEntries(let issues):
            issues.map { issue in
                issue.serverName.isEmpty ? issue.message : "\(issue.serverName)：\(issue.message)"
            }.joined(separator: "\n")
        }
    }
}

@MainActor
@Observable
final class IOSMcpConfigStore {
    private let userDefaults: UserDefaults
    private let storageKey = "app.amber.ios.mcpServers"
    private let loadCredential: (String) -> String?
    private let storeCredential: (String, String) -> Bool
    private let deleteCredential: (String) -> Bool

    /// [Slice 3] Shared instance so ChatViewModel can build an IOSMcpManager
    /// that reads the same persisted MCP server config as McpServersView
    /// (both read the same UserDefaults key).
    static let shared = IOSMcpConfigStore()

    private(set) var servers: [IOSMcpServerConfig] = []

    init(
        userDefaults: UserDefaults = .standard,
        loadCredential: @escaping (String) -> String? = IOSCredentialSideTable.load,
        storeCredential: @escaping (String, String) -> Bool = IOSCredentialSideTable.store,
        deleteCredential: @escaping (String) -> Bool = IOSCredentialSideTable.delete
    ) {
        self.userDefaults = userDefaults
        self.loadCredential = loadCredential
        self.storeCredential = storeCredential
        self.deleteCredential = deleteCredential
        self.servers = Self.loadServers(from: userDefaults, key: storageKey, loadCredential: loadCredential)
    }

    @discardableResult
    func add(_ server: IOSMcpServerConfig) -> Bool {
        (try? upsert(server)) != nil
    }

    func addBatch(_ incoming: [IOSMcpServerConfig]) throws {
        let existing = Set(servers.map(\.name))
        var seen = Set<String>()
        for server in incoming {
            if existing.contains(server.name) || !seen.insert(server.name).inserted {
                throw IOSMcpImportError.liveNameConflict(server.name)
            }
        }
        try commit(incoming, replacing: [])
    }

    func upsert(_ server: IOSMcpServerConfig, replacing originalName: String? = nil) throws {
        try commit([server], replacing: [server.name, originalName ?? server.name])
    }

    private func commit(_ incoming: [IOSMcpServerConfig], replacing names: Set<String>) throws {
        guard !incoming.contains(where: { $0.headers.values.contains(IOSCredentialRedactor.mask) }) else {
            throw IOSMcpConfigError.missingCredential
        }
        let incoming = incoming.map { $0.droppingConflictingTools() }
        let next = servers.filter { !names.contains($0.name) } + incoming
        let data = try Self.encodedServers(next)
        let previous = Self.credentials(in: servers.filter { names.contains($0.name) })
        let proposed = Self.credentials(in: incoming)

        // A later header can fail after an earlier one was updated in place.
        var written: [(key: String, previous: String?)] = []
        for (key, value) in proposed.sorted(by: { $0.key < $1.key }) {
            let old = loadCredential(key)
            guard old != value else { continue }
            guard storeCredential(key, value) else {
                var restored = true
                for entry in written.reversed() {
                    if let original = entry.previous {
                        if original == IOSCredentialRedactor.mask || !storeCredential(entry.key, original) { restored = false }
                    } else if !deleteCredential(entry.key) {
                        restored = false
                    }
                }
                throw restored ? IOSMcpConfigError.credentialWriteFailed : IOSMcpConfigError.credentialRollbackFailed
            }
            written.append((key, old ?? previous[key]))
        }
        userDefaults.set(data, forKey: storageKey)
        servers = next
        for key in previous.keys where proposed[key] == nil {
            _ = deleteCredential(key)
        }
    }

    func parseImport(json: String) -> IOSMcpImportParseResult {
        let parsed = McpImportParserKt.parseMcpServersWithDiagnostics(json: json)
        var errors = parsed.errors.map {
            IOSMcpImportParseIssue(
                serverName: $0.serverName,
                code: $0.code,
                message: $0.message
            )
        }
        var servers: [IOSMcpServerConfig] = []
        for sharedServer in parsed.servers {
            if let server = IOSMcpServerConfig(sharedServer) {
                servers.append(server)
            } else {
                errors.append(IOSMcpImportParseIssue(
                    serverName: sharedServer.commonOptions.name,
                    code: "invalid_server",
                    message: "MCP 服务配置无法转换为 iOS 支持的类型。"
                ))
            }
        }
        return IOSMcpImportParseResult(servers: servers, errors: errors)
    }

    @discardableResult
    func importServers(json: String) throws -> Int {
        let parsed = parseImport(json: json)
        guard parsed.errors.isEmpty else {
            throw IOSMcpImportParsingError.invalidEntries(parsed.errors)
        }
        try addBatch(parsed.servers)
        return parsed.servers.count
    }

    func remove(named name: String) {
        let removed = servers.filter { $0.name == name }
        servers.removeAll { $0.name == name }
        persist()
        for key in Self.credentials(in: removed).keys { _ = deleteCredential(key) }
    }

    @discardableResult
    func setEnabled(named name: String, enabled: Bool) -> Bool {
        guard let index = servers.firstIndex(where: { $0.name == name }) else { return false }
        servers[index] = servers[index].withEnabled(enabled)
        persist()
        return true
    }

    @discardableResult
    func mergeDiscoveredTools(named name: String, tools discoveredTools: [IOSMcpTool]) -> [IOSMcpTool]? {
        guard let index = servers.firstIndex(where: { $0.name == name }),
              Set(discoveredTools.map(\.name)).count == discoveredTools.count else { return nil }
        let existingByName = Dictionary(uniqueKeysWithValues: servers[index].tools.map { ($0.name, $0) })
        let merged = discoveredTools.map { discovered in
            guard let existing = existingByName[discovered.name] else { return discovered }
            return IOSMcpTool(
                name: discovered.name,
                description: discovered.description ?? existing.description,
                enabled: existing.enabled,
                inputSchema: discovered.inputSchema ?? existing.inputSchema
            )
        }
        servers[index] = servers[index].withTools(merged)
        persist()
        return merged
    }

    @discardableResult
    func setToolEnabled(serverName: String, toolName: String, enabled: Bool) -> Bool {
        guard let index = servers.firstIndex(where: { $0.name == serverName }) else { return false }
        var tools = servers[index].tools
        guard let toolIndex = tools.firstIndex(where: { $0.name == toolName }) else { return false }
        tools[toolIndex] = tools[toolIndex].withEnabled(enabled)
        servers[index] = servers[index].withTools(tools)
        persist()
        return true
    }

    private static func credentials(in servers: [IOSMcpServerConfig]) -> [String: String] {
        var credentials: [String: String] = [:]
        for server in servers {
            for (name, value) in server.headers where IOSCredentialRedactor.isHeaderSensitive(name) {
                credentials[IOSCredentialSideTable.mcpHeader(serverName: server.name, headerName: name)] = value
            }
        }
        return credentials
    }

    // Toggles and discovery never change credentials, even if the Keychain was unavailable at load.
    private func persist() {
        guard let data = try? Self.encodedServers(servers) else { return }
        userDefaults.set(data, forKey: storageKey)
    }

    private static func encodedServers(_ servers: [IOSMcpServerConfig]) throws -> Data {
        let stored = servers.map { server -> IOSMcpStoredServer in
            var entry = IOSMcpStoredServer(server)
            entry.redactSensitiveHeaders()
            return entry
        }
        return try JSONEncoder().encode(stored)
    }

    private static func loadServers(
        from defaults: UserDefaults, key: String, loadCredential: (String) -> String?
    ) -> [IOSMcpServerConfig] {
        guard let data = defaults.data(forKey: key),
              let stored = try? JSONDecoder().decode([IOSMcpStoredServer].self, from: data) else {
            return []
        }
        // Scheme B: rehydrate credential header values from the Keychain
        // side-table so the reloaded MCP client can authenticate.
        return stored.map { storedServer in
            var headers = storedServer.headers
            for (name, value) in headers where value == IOSCredentialRedactor.mask {
                if let real = loadCredential(IOSCredentialSideTable.mcpHeader(serverName: storedServer.name, headerName: name)) {
                    headers[name] = real
                }
            }
            return storedServer.config.withHeaders(headers).droppingConflictingTools()
        }
    }
}

extension IOSMcpServerConfig {
    init?(_ sharedConfig: McpServerConfig) {
        let options = sharedConfig.commonOptions
        let headers = Dictionary(uniqueKeysWithValues: options.headers.compactMap { pair -> (String, String)? in
            guard let first = pair.first as? String, let second = pair.second as? String else { return nil }
            return (first, second)
        })

        let tools = options.tools.map {
            IOSMcpTool(name: $0.name, description: $0.description_, enabled: $0.enable)
        }

        if let http = sharedConfig as? McpServerConfig.StreamableHTTPServer {
            self = .streamableHTTP(name: options.name, url: http.url, headers: headers, enabled: options.enable, tools: tools)
        } else if let sse = sharedConfig as? McpServerConfig.SseTransportServer {
            self = .sse(name: options.name, url: sse.url, headers: headers, enabled: options.enable, tools: tools)
        } else {
            return nil
        }
    }
}
