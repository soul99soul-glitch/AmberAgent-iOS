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
    private struct UncheckedUserDefaultsBox: @unchecked Sendable {
        let defaults: UserDefaults
    }

    @ObservationIgnored private let userDefaults: UserDefaults
    @ObservationIgnored private let storageKey = "app.amber.ios.mcpServers"
    @ObservationIgnored private let customCredentialLoader: ((String) -> String?)?
    private var loadCredential: (String) -> String? { customCredentialLoader ?? IOSCredentialSideTable.load }
    @ObservationIgnored private let storeCredential: (String, String) -> Bool
    @ObservationIgnored private let deleteCredential: (String) -> Bool
    @ObservationIgnored private var isHydrated: Bool
    @ObservationIgnored private var hydrationTask: Task<Void, Never>?
    @ObservationIgnored private var _servers: [IOSMcpServerConfig] = []

    /// [Slice 3] Shared instance so ChatViewModel can build an IOSMcpManager
    /// that reads the same persisted MCP server config as McpServersView
    /// (both read the same UserDefaults key).
    static let shared = IOSMcpConfigStore(deferInitialLoad: true)

    var servers: [IOSMcpServerConfig] {
        access(keyPath: \.servers)
        if !isHydrated {
            ensureHydratedSyncIfNeeded()
        }
        return _servers
    }

    init(
        userDefaults: UserDefaults = .standard,
        loadCredential: ((String) -> String?)? = nil,
        storeCredential: @escaping (String, String) -> Bool = IOSCredentialSideTable.store,
        deleteCredential: @escaping (String) -> Bool = IOSCredentialSideTable.delete,
        deferInitialLoad: Bool = false
    ) {
        self.userDefaults = userDefaults
        self.customCredentialLoader = loadCredential
        self.storeCredential = storeCredential
        self.deleteCredential = deleteCredential
        if deferInitialLoad {
            self._servers = []
            self.isHydrated = false
        } else {
            self._servers = Self.loadServers(from: userDefaults, key: storageKey, loadCredential: loadCredential ?? IOSCredentialSideTable.load)
            self.isHydrated = true
        }
    }

    func hydrateAsyncIfNeeded() async {
        guard !isHydrated else { return }
        if let existing = hydrationTask {
            await existing.value
            return
        }
        let defaultsBox = UncheckedUserDefaultsBox(defaults: userDefaults)
        let key = storageKey
        // Only the synchronized Keychain side table is safe to invoke off MainActor.
        // An injected loader may close over mutable, actor-isolated state.
        let customLoader = customCredentialLoader
        let task = Task<Void, Never> { @MainActor [weak self] in
            let loaded: [IOSMcpServerConfig]
            if let customLoader {
                let stored = await Task.detached(priority: .utility) {
                    Self.decodeServers(from: defaultsBox.defaults, key: key)
                }.value
                guard self?.isHydrated == false else { return }
                loaded = Self.restoreHeaders(stored, loadCredential: customLoader)
            } else {
                loaded = await Task.detached(priority: .utility) {
                    Self.loadServers(from: defaultsBox.defaults, key: key, loadCredential: IOSCredentialSideTable.load)
                }.value
            }
            guard let self else { return }
            defer { self.hydrationTask = nil }
            guard !self.isHydrated else { return }
            self.withMutation(keyPath: \.servers) {
                self._servers = loaded
                self.isHydrated = true
            }
        }
        hydrationTask = task
        await task.value
    }

    private func ensureHydratedSyncIfNeeded() {
        guard !isHydrated else { return }
        hydrationTask?.cancel()
        hydrationTask = nil
        _servers = Self.loadServers(from: userDefaults, key: storageKey, loadCredential: loadCredential)
        isHydrated = true
    }

    private func setServers(_ next: [IOSMcpServerConfig]) {
        withMutation(keyPath: \.servers) {
            _servers = next
        }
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
        ensureHydratedSyncIfNeeded()
        guard !incoming.contains(where: { $0.headers.values.contains(IOSCredentialRedactor.mask) }) else {
            throw IOSMcpConfigError.missingCredential
        }
        let incoming = incoming.map { $0.droppingConflictingTools() }
        let next = _servers.filter { !names.contains($0.name) } + incoming
        let data = try Self.encodedServers(next)
        let previous = Self.credentials(in: _servers.filter { names.contains($0.name) })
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
        setServers(next)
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
        ensureHydratedSyncIfNeeded()
        let removed = _servers.filter { $0.name == name }
        var next = _servers
        next.removeAll { $0.name == name }
        setServers(next)
        persist()
        for key in Self.credentials(in: removed).keys { _ = deleteCredential(key) }
    }

    @discardableResult
    func setEnabled(named name: String, enabled: Bool) -> Bool {
        ensureHydratedSyncIfNeeded()
        guard let index = _servers.firstIndex(where: { $0.name == name }) else { return false }
        var next = _servers
        next[index] = next[index].withEnabled(enabled)
        setServers(next)
        persist()
        return true
    }

    @discardableResult
    func mergeDiscoveredTools(named name: String, tools discoveredTools: [IOSMcpTool]) -> [IOSMcpTool]? {
        ensureHydratedSyncIfNeeded()
        guard let index = _servers.firstIndex(where: { $0.name == name }),
              Set(discoveredTools.map(\.name)).count == discoveredTools.count else { return nil }
        let existingByName = Dictionary(uniqueKeysWithValues: _servers[index].tools.map { ($0.name, $0) })
        let merged = discoveredTools.map { discovered in
            guard let existing = existingByName[discovered.name] else { return discovered }
            return IOSMcpTool(
                name: discovered.name,
                description: discovered.description ?? existing.description,
                enabled: existing.enabled,
                inputSchema: discovered.inputSchema ?? existing.inputSchema
            )
        }
        var next = _servers
        next[index] = next[index].withTools(merged)
        setServers(next)
        persist()
        return merged
    }

    @discardableResult
    func setToolEnabled(serverName: String, toolName: String, enabled: Bool) -> Bool {
        ensureHydratedSyncIfNeeded()
        guard let index = _servers.firstIndex(where: { $0.name == serverName }) else { return false }
        var tools = _servers[index].tools
        guard let toolIndex = tools.firstIndex(where: { $0.name == toolName }) else { return false }
        tools[toolIndex] = tools[toolIndex].withEnabled(enabled)
        var next = _servers
        next[index] = next[index].withTools(tools)
        setServers(next)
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
        guard let data = try? Self.encodedServers(_servers) else { return }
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

    private nonisolated static func loadServers(
        from defaults: UserDefaults, key: String, loadCredential: (String) -> String?
    ) -> [IOSMcpServerConfig] {
        restoreHeaders(decodeServers(from: defaults, key: key), loadCredential: loadCredential)
    }

    private nonisolated static func decodeServers(from defaults: UserDefaults, key: String) -> [IOSMcpStoredServer] {
        guard let data = defaults.data(forKey: key) else { return [] }
        return (try? JSONDecoder().decode([IOSMcpStoredServer].self, from: data)) ?? []
    }

    private nonisolated static func restoreHeaders(
        _ stored: [IOSMcpStoredServer], loadCredential: (String) -> String?
    ) -> [IOSMcpServerConfig] {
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
