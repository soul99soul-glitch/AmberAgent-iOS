import Foundation
import Observation
@preconcurrency import Shared

enum IOSCapabilityGate: String, CaseIterable, Identifiable, Codable {
    case skills
    case mcp
    case webMount
    case miniApps
    case subAgents
    case modelCouncil
    case remoteRuntime
    case remoteSync
    case standaloneSearch
    case workspace

    var id: String { rawValue }

    var title: String {
        switch self {
        case .skills: "技能"
        case .mcp: "MCP"
        case .webMount: IOSAppLocalization.string("WebMount", defaultValue: "WebMount")
        case .miniApps: "小应用"
        case .subAgents: "子代理"
        case .modelCouncil: "模型议会"
        case .remoteRuntime: "远程执行"
        case .remoteSync: "远端同步"
        case .standaloneSearch: "全局搜索"
        case .workspace: "工作区"
        }
    }

    var disabledReason: String {
        switch self {
        case .skills:
            "需要开启技能系统后才能管理本机技能。"
        case .mcp:
            "需要开启 MCP 后才会连接服务器或向聊天声明 MCP 工具。"
        case .webMount:
            "站点是正式高级能力，入口默认可用。"
        case .miniApps:
            "小应用是正式高级能力，入口默认可用。"
        case .subAgents:
            "子代理是正式高级能力，入口默认可用。"
        case .modelCouncil:
            "模型议会是正式高级能力，入口默认可用。"
        case .remoteRuntime:
            "需要开启远程执行后才能配置运行环境或创建远程命令任务。"
        case .remoteSync:
            "需要开启远端同步后才会显示 WebDAV 和远端快照操作。"
        case .standaloneSearch:
            "需要开启全局搜索后才会显示独立搜索页。"
        case .workspace:
            "需要开启工作区后才会显示工作区和助手入口。"
        }
    }
}

struct IOSCapabilityGateSettings: Codable, Equatable {
    var skills = false
    var mcp = false
    var webMount = false
    var miniApps = false
    var subAgents = false
    var modelCouncil = false
    var remoteRuntime = false
    var remoteSync = false
    var standaloneSearch = false
    var workspace = false

    init() {}

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.skills = try container.decodeIfPresent(Bool.self, forKey: .skills) ?? false
        self.mcp = try container.decodeIfPresent(Bool.self, forKey: .mcp) ?? false
        self.webMount = try container.decodeIfPresent(Bool.self, forKey: .webMount) ?? false
        self.miniApps = try container.decodeIfPresent(Bool.self, forKey: .miniApps) ?? false
        self.subAgents = try container.decodeIfPresent(Bool.self, forKey: .subAgents) ?? false
        self.modelCouncil = try container.decodeIfPresent(Bool.self, forKey: .modelCouncil) ?? false
        self.remoteRuntime = try container.decodeIfPresent(Bool.self, forKey: .remoteRuntime) ?? false
        self.remoteSync = try container.decodeIfPresent(Bool.self, forKey: .remoteSync) ?? false
        self.standaloneSearch = try container.decodeIfPresent(Bool.self, forKey: .standaloneSearch) ?? false
        self.workspace = try container.decodeIfPresent(Bool.self, forKey: .workspace) ?? false
    }

    func isEnabled(_ gate: IOSCapabilityGate) -> Bool {
        true
    }

    mutating func set(_ gate: IOSCapabilityGate, enabled: Bool) {
        // Capability gates are kept for persisted-data compatibility only.
        // Product-level visibility is always on; each feature owns its real configuration.
    }
}

/// Read-write access to a real, seeded KMP `Settings` snapshot on iOS.
///
/// On init it calls the KMP `IosSettingsDefaults.shared.defaultSeededSettings()`.
/// User edits are persisted to UserDefaults (JSON) and merged on read.
///
/// WRITE-BACK: council seats / model defaults are persisted to UserDefaults
/// as JSON and survive app restart. This is a real iOS-local persistence
/// layer (not Android DataStore, not orphan save — it's the canonical
/// settings store for iOS, same role as SettingsStore for baseUrl/apiKey).
@Observable
final class IOSSharedSettingsStore {

    @ObservationIgnored private(set) var snapshot: Settings
    private(set) var revision: Int = 0
    private(set) var credentialPersistenceError: String?

    @ObservationIgnored private let loadCredential: (String) -> String?
    @ObservationIgnored private let storeCredential: (String, String) -> Bool
    @ObservationIgnored private let deleteCredential: (String) -> Bool
    @ObservationIgnored private var searchProviderMirror: [[String: String]] = []

    let defaults: UserDefaults
    // Background runs can build their own settings store while the UI stays open.
    @MainActor private static let deviceBudget = ResidentMemoryBudget(defaults: .standard)
    @MainActor @ObservationIgnored private(set) lazy var residentBudget = defaults === UserDefaults.standard
        ? Self.deviceBudget : ResidentMemoryBudget(defaults: defaults)
    private static let hiddenModelsKey = "app.amber.ios.hiddenModels.v1"
    private(set) var hiddenModelIDs: [String: Set<String>]
    let magpieRoutes: MagpieGatewayRoutes
    // Old snapshots encode defaults too. Honor their saved limit, including 2.
    private let subAgentLimitConfiguredKey = "app.amber.ios.subAgentLimitConfigured"
    var hasConfiguredSubAgentLimit: Bool {
        get { defaults.object(forKey: subAgentLimitConfiguredKey) as? Bool ?? (defaults.object(forKey: fullSettingsJsonKey) != nil) }
        set { defaults.set(newValue, forKey: subAgentLimitConfiguredKey) }
    }
    private let fullSettingsJsonKey = "app.amber.ios.sharedSettingsJson"
    private let seatsKey = "app.amber.ios.councilSeats"
    private let remoteSyncStatusKey = "app.amber.ios.remoteSyncStatus"
    private let capabilityGatesKey = "app.amber.ios.capabilityGates.v1"
    private let jevSettingsKey = "app.amber.ios.jevSettings.v1"
    private static let jevSnapshotLock = NSLock()
    nonisolated(unsafe) private static var jevPersistedSnapshot: IOSJevSettings?

    private static func invalidateJevPersistedSnapshot() {
        jevSnapshotLock.lock()
        defer { jevSnapshotLock.unlock() }
        jevPersistedSnapshot = nil
    }

    private(set) var capabilityGates: IOSCapabilityGateSettings
    /// Jev 快速判断设置（独立版本化；API Key 在 Keychain side-table，不在此持久化）。
    private(set) var jevSettings: IOSJevSettings

    init(
        userDefaults: UserDefaults = .standard,
        loadCredential: @escaping (String) -> String? = IOSCredentialSideTable.load,
        storeCredential: @escaping (String, String) -> Bool = IOSCredentialSideTable.store,
        deleteCredential: @escaping (String) -> Bool = IOSCredentialSideTable.delete
    ) {
        self.defaults = userDefaults
        let hidden = userDefaults.dictionary(forKey: Self.hiddenModelsKey) as? [String: [String]] ?? [:]
        hiddenModelIDs = hidden.mapValues { Set($0) }
        magpieRoutes = userDefaults === UserDefaults.standard ? .shared : MagpieGatewayRoutes(defaults: userDefaults)
        self.loadCredential = loadCredential
        self.storeCredential = storeCredential
        self.deleteCredential = deleteCredential
        if let data = defaults.data(forKey: capabilityGatesKey),
           let decoded = try? JSONDecoder().decode(IOSCapabilityGateSettings.self, from: data) {
            self.capabilityGates = decoded
        } else {
            self.capabilityGates = IOSCapabilityGateSettings()
        }
        self.jevSettings = Self.decodePersistedJevSettings(defaults: userDefaults, load: loadCredential)
        let stored = defaults.string(forKey: fullSettingsJsonKey).flatMap {
            try? IOSCredentialRedactor.decodeSettings($0, loadCredential: loadCredential, decode: Self.decodeSettings)
        }
        self.snapshot = stored?.snapshot ?? IosSettingsDefaults.shared.defaultSeededSettings()
        if stored != nil { saveHiddenModels(hiddenModelIDs) }
        searchProviderMirror = defaults.array(forKey: searchProvidersKey) as? [[String: String]] ?? []
        // iOS identity: introduce as "Amber" and don't claim to run on Android.
        // Applied on every load (idempotent) so persisted snapshots are rebranded too.
        let soulBeforeRebrand = self.snapshot.agentRuntime.agentSoulMarkdown
        self.snapshot = IosSettingsMutations.shared.rebrandAmberIdentity(settings: self.snapshot)
        let soulAfterRebrand = self.snapshot.agentRuntime.agentSoulMarkdown
        let soulMigratedFromFactory = IosSettingsMutations.shared.isLegacyFactoryAgentSoulMarkdown(
            value: soulBeforeRebrand
        ) && soulAfterRebrand != soulBeforeRebrand
        let beforeReasoningMigration = self.snapshot
        self.snapshot = IosSettingsMutations.shared.migrateLegacyCodexGpt6Reasoning(settings: self.snapshot)
        let reasoningMigrated = self.snapshot !== beforeReasoningMigration
        if stored?.hasPlaintextAPIKey == true || soulMigratedFromFactory || reasoningMigrated {
            persistRuntimeSettings(self.snapshot)
        }
    }

    func setHidden(_ hidden: Bool, modelIDs: Set<String>, providerId: String) {
        var next = hiddenModelIDs
        let previous = next[providerId] ?? []
        next[providerId] = hidden ? previous.union(modelIDs) : previous.subtracting(modelIDs)
        if saveHiddenModels(next) { revision &+= 1 }
    }

    @discardableResult
    private func saveHiddenModels(_ proposed: [String: Set<String>]) -> Bool {
        var valid = [String: Set<String>]()
        if !proposed.isEmpty {
            for provider in snapshot.providers {
                let id = provider.id.description()
                guard let hidden = proposed[id] else { continue }
                let retained = hidden.intersection(provider.models.map(\.modelId))
                if !retained.isEmpty { valid[id] = retained }
            }
        }
        guard valid != hiddenModelIDs else { return false }
        defaults.set(valid.mapValues { $0.sorted() }, forKey: Self.hiddenModelsKey)
        hiddenModelIDs = valid
        return true
    }

    /// Reads the apiKey from a provider by sealed type.
    private static func apiKey(of provider: ProviderSetting) -> String {
        if let openAI = provider as? ProviderSetting.OpenAI { return openAI.apiKey }
        if let claude = provider as? ProviderSetting.Claude { return claude.apiKey }
        if let google = provider as? ProviderSetting.Google { return google.apiKey }
        return ""
    }

    private static func searchApiKey(of service: SearchServiceOptions) -> String {
        if let service = service as? SearchServiceOptions.ZhipuOptions { return service.apiKey }
        if let service = service as? SearchServiceOptions.TavilyOptions { return service.apiKey }
        if let service = service as? SearchServiceOptions.ExaOptions { return service.apiKey }
        if let service = service as? SearchServiceOptions.LinkUpOptions { return service.apiKey }
        if let service = service as? SearchServiceOptions.BraveOptions { return service.apiKey }
        if let service = service as? SearchServiceOptions.SerperOptions { return service.apiKey }
        if let service = service as? SearchServiceOptions.SerpApiOptions { return service.apiKey }
        if let service = service as? SearchServiceOptions.MetasoOptions { return service.apiKey }
        if let service = service as? SearchServiceOptions.OllamaOptions { return service.apiKey }
        if let service = service as? SearchServiceOptions.PerplexityOptions { return service.apiKey }
        if let service = service as? SearchServiceOptions.FirecrawlOptions { return service.apiKey }
        if let service = service as? SearchServiceOptions.JinaOptions { return service.apiKey }
        if let service = service as? SearchServiceOptions.BochaOptions { return service.apiKey }
        if let service = service as? SearchServiceOptions.AmberAgentSearchOptions { return service.apiKey }
        if let service = service as? SearchServiceOptions.GrokOptions { return service.apiKey }
        return ""
    }

    @discardableResult
    func restoreSnapshot(_ settings: Settings) -> Bool {
        let runtime = try? IOSCredentialRedactor.decodeSettings(
            IosSettingsJsonBridge.shared.encode(settings: settings),
            loadCredential: loadCredential, decode: Self.decodeSettings
        )
        return persistRuntimeSettings(runtime?.snapshot ?? settings)
    }

    /// A backup owns its endpoints, but it cannot authorize sending this device's
    /// provider credentials to a different origin. Keep model UUIDs (chat selection),
    /// while isolating both the provider's local headers and its Keychain references.
    func restoreBackupSnapshot(
        _ settings: Settings, routes: [String: MagpieGatewayRouteConfig] = [:],
        hiddenModels: [String: Set<String>]? = nil
    ) throws -> Bool {
        let encoded = IosSettingsJsonBridge.shared.encode(settings: settings)
        guard var root = try JSONSerialization.jsonObject(with: Data(encoded.utf8)) as? [String: Any],
              var rows = root["providers"] as? [[String: Any]] else {
            throw IOSSyncBackupError.invalidArchive("备份服务商配置无效")
        }

        var isolatedIDs = Set<String>()
        var restoredRoutes = [String: MagpieGatewayRouteConfig]()
        var restoredHidden = [String: Set<String>]()
        let oldRoutes = magpieRoutes.export(snapshot.providers)
        func isolateIfNeeded(_ row: inout [String: Any], active: ProviderSetting?, routesChanged: Bool = false) -> Bool {
            guard let id = row["id"] as? String else { return false }
            if !routesChanged, let url = row["baseUrl"] as? String, let origin = Self.providerOrigin(url),
               let active, active.id.description() == id,
               Self.providerOrigin(ChatProviderConfiguration.baseURL(of: active)) == origin {
                return false
            }
            // A missing owner also cannot vouch for leftover keys on a repeated import.
            let replacement = UUID().uuidString.lowercased()
            isolatedIDs.insert(id)
            isolatedIDs.insert(replacement)
            row["id"] = replacement
            return true
        }
        for index in rows.indices {
            let providerID = rows[index]["id"] as? String
            let active = snapshot.providers.first { $0.id.description() == providerID }
            let route = providerID.flatMap { routes[$0] }?.normalized
            if let route {
                guard route.isMagpieGateway, let base = route.candidates().first?.url.absoluteString,
                      base == rows[index]["baseUrl"] as? String,
                      settings.providers[index] is ProviderSetting.OpenAI else {
                    throw IOSSyncBackupError.invalidArchive("Magpie 网关地址无效")
                }
            }
            _ = isolateIfNeeded(&rows[index], active: active, routesChanged: providerID.flatMap { oldRoutes[$0] } != route)
            if let id = rows[index]["id"] as? String {
                restoredRoutes[id] = route
                if let providerID { restoredHidden[id] = hiddenModels?[providerID] }
            }
            guard var models = rows[index]["models"] as? [[String: Any]] else { continue }
            var previousOverrides: [String: ProviderSetting] = [:]
            for model in active?.models ?? [] {
                if let override = model.providerOverwrite { previousOverrides[model.id.description()] = override }
            }
            for modelIndex in models.indices {
                guard let id = models[modelIndex]["id"] as? String else { continue }
                let previous = previousOverrides[id]
                if var override = models[modelIndex]["providerOverwrite"] as? [String: Any] {
                    guard isolateIfNeeded(&override, active: previous) else { continue }
                    models[modelIndex]["providerOverwrite"] = override
                    isolatedIDs.insert(id)
                } else if previous != nil {
                    // The model now targets its parent instead of the old override.
                    isolatedIDs.insert(id)
                }
            }
            rows[index]["models"] = models
        }
        func commitRoutes(_ saved: Bool) -> Bool {
            guard saved else { return false }
            hasConfiguredSubAgentLimit = true
            if hiddenModels != nil { saveHiddenModels(restoredHidden) }
            for id in Set(oldRoutes.keys).union(restoredRoutes.keys) {
                magpieRoutes.save(restoredRoutes[id], id: id)
            }
            return true
        }
        guard !isolatedIDs.isEmpty else { return commitRoutes(restoreSnapshot(settings)) }
        root["providers"] = rows
        let json = try JSONSerialization.data(withJSONObject: root)
        func isolated(_ key: String) -> Bool {
            // Assistant request headers/bodies are combined with every selected model.
            if key.hasPrefix("settings.root.assistants["),
               key.contains(".customHeaders[") || key.contains(".customBodies[") { return true }
            return isolatedIDs.contains { id in
                key == IOSCredentialSideTable.providerApiKey(providerId: id) || key.contains("[\(id)#")
            }
        }
        let restored = try IOSCredentialRedactor.decodeSettings(
            String(decoding: json, as: UTF8.self),
            loadCredential: { isolated($0) ? nil : self.loadCredential($0) },
            decode: Self.decodeSettings
        )
        return commitRoutes(persistRuntimeSettings(restored.snapshot, preservingCredential: isolated))
    }

    private static func providerOrigin(_ value: String) -> URLComponents? {
        guard let url = URLComponents(string: value.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
              let host = url.host?.lowercased(), !host.isEmpty else { return nil }
        var origin = URLComponents()
        origin.scheme = scheme
        origin.host = host
        origin.port = url.port ?? (scheme == "https" ? 443 : 80)
        return origin
    }

    @discardableResult
    private func persistRuntimeSettings(
        _ runtimeSettings: Settings, preservingCredential: (String) -> Bool = { _ in false }
    ) -> Bool {
        let previous = Self.credentialValues(in: snapshot)
        let proposed = Self.credentialValues(in: runtimeSettings)
        var written: [(key: String, previous: String?)] = []
        for key in proposed.values.keys.sorted() {
            guard let value = proposed.values[key] else { continue }
            let oldValue = loadCredential(key)
            guard oldValue != value else { continue }
            guard storeCredential(key, value) else {
                var rollbackSucceeded = true
                for entry in written.reversed() {
                    if let oldValue = entry.previous {
                        if !storeCredential(entry.key, oldValue) { rollbackSucceeded = false }
                    } else {
                        if !deleteCredential(entry.key) { rollbackSucceeded = false }
                    }
                }
                credentialPersistenceError = rollbackSucceeded
                    ? "凭据未能安全保存，设置没有提交。请重试。"
                    : "凭据保存失败，设置没有提交，部分旧凭据未能恢复。请重新保存。"
                return false
            }
            written.append((key, oldValue))
        }
        // Commit the masked configuration only after every required credential succeeded.
        if runtimeSettings.agentRuntime.subAgent.maxConcurrentRuns != snapshot.agentRuntime.subAgent.maxConcurrentRuns {
            hasConfiguredSubAgentLimit = true
        } else if defaults.object(forKey: subAgentLimitConfiguredKey) == nil {
            hasConfiguredSubAgentLimit = defaults.object(forKey: fullSettingsJsonKey) != nil
        }
        defaults.set(proposed.json, forKey: fullSettingsJsonKey)
        snapshot = runtimeSettings
        saveHiddenModels(hiddenModelIDs)
        for key in Set(previous.values.keys).subtracting(proposed.values.keys) where !preservingCredential(key) {
            _ = deleteCredential(key)
        }
        credentialPersistenceError = nil
        revision &+= 1
        return true
    }

    private static func credentialValues(in settings: Settings) -> (json: String, values: [String: String]) {
        var values: [String: String] = [:]
        let json = IOSCredentialRedactor.redact(IosSettingsJsonBridge.shared.encode(settings: settings)) { path, value in
            values[IOSCredentialSideTable.settingsPath(path)] = value
        }
        for provider in settings.providers {
            let value = apiKey(of: provider)
            if !value.isEmpty, value != IOSCredentialRedactor.mask {
                values[IOSCredentialSideTable.providerApiKey(providerId: provider.id.description())] = value
            }
        }
        for service in settings.searchServices {
            let value = searchApiKey(of: service)
            if !value.isEmpty, value != IOSCredentialRedactor.mask {
                values[IOSCredentialSideTable.searchServiceApiKey(serviceId: service.id.description())] = value
            }
        }
        return (json, values)
    }

    func isCapabilityGateEnabled(_ gate: IOSCapabilityGate) -> Bool {
        capabilityGates.isEnabled(gate)
    }

    func setCapabilityGate(_ gate: IOSCapabilityGate, enabled: Bool) {
        capabilityGates.set(gate, enabled: enabled)
        persistCapabilityGates()
    }

    private func persistCapabilityGates() {
        if let data = try? JSONEncoder().encode(capabilityGates) {
            defaults.set(data, forKey: capabilityGatesKey)
        }
    }

    // MARK: - Jev 快速判断（Phase 1：设置/凭据/模式/范围）

    /// 更新并持久化 Jev 设置。revision 递增使在途判断的返回值失效、缓存失效。
    func updateJevSettings(_ settings: IOSJevSettings) {
        var settings = settings
        settings.bailianVoiceEndpoint = Self.voiceEndpoint(for: settings, defaults: defaults, load: loadCredential)
        let routeChanged = settings.apiStyle != jevSettings.apiStyle || settings.resolvedEndpoint != jevSettings.resolvedEndpoint
        IOSJevDecisionCoordinator.shared.beginConfigurationChange()
        defer { IOSJevDecisionCoordinator.shared.endConfigurationChange() }
        jevSettings = settings
        if let data = try? JSONEncoder().encode(settings) {
            defaults.set(data, forKey: jevSettingsKey)
        }
        if routeChanged {
            IOSJevDecisionCoordinator.shared.resetAuthState()
        }
        Self.invalidateJevPersistedSnapshot()
        IOSJevWebMountLoopService.sharedReplay.clear()
    }

    /// 保存当前（或指定）供应商的 API Key。Keychain 写入成功才更新 UI 状态；失败时保持原可用 Key。
    /// 成功后解除协调器的认证暂停（凭据已变化）。
    @discardableResult
    func storeJevApiKey(_ key: String, for style: IOSJevAPIStyle? = nil) -> Bool {
        let sanitized = IOSJevClient.sanitizedAPIKey(key)
        guard !sanitized.isEmpty else { return false }
        let keyRef = IOSCredentialSideTable.jevApiKey(for: style ?? jevSettings.apiStyle)
        IOSJevDecisionCoordinator.shared.beginConfigurationChange()
        defer { IOSJevDecisionCoordinator.shared.endConfigurationChange() }
        guard IOSCredentialSideTable.store(key: keyRef, value: sanitized) else {
            return false
        }
        IOSJevDecisionCoordinator.shared.resetAuthState()
        IOSJevWebMountLoopService.sharedReplay.clear()
        var settings = jevSettings
        settings.bumpRevision()
        jevSettings = settings
        if let data = try? JSONEncoder().encode(settings) {
            defaults.set(data, forKey: jevSettingsKey)
        }
        Self.invalidateJevPersistedSnapshot()
        return true
    }

    /// 清除当前（或指定）供应商的 API Key（Keychain + 缓存失效 + revision 递增使在途结果不可应用）。
    func clearJevApiKey(for style: IOSJevAPIStyle? = nil) {
        let keyRef = IOSCredentialSideTable.jevApiKey(for: style ?? jevSettings.apiStyle)
        IOSJevDecisionCoordinator.shared.beginConfigurationChange()
        defer { IOSJevDecisionCoordinator.shared.endConfigurationChange() }
        IOSCredentialSideTable.delete(key: keyRef)
        IOSJevDecisionCoordinator.shared.resetAuthState()
        IOSJevWebMountLoopService.sharedReplay.clear()
        var settings = jevSettings
        settings.bumpRevision()
        jevSettings = settings
        if let data = try? JSONEncoder().encode(settings) {
            defaults.set(data, forKey: jevSettingsKey)
        }
        Self.invalidateJevPersistedSnapshot()
    }

    func loadJevApiKey(for style: IOSJevAPIStyle? = nil) -> String {
        let keyRef = IOSCredentialSideTable.jevApiKey(for: style ?? jevSettings.apiStyle)
        return IOSJevClient.sanitizedAPIKey(IOSCredentialSideTable.load(key: keyRef) ?? "")
    }

    func hasJevApiKey(for style: IOSJevAPIStyle? = nil) -> Bool {
        !loadJevApiKey(for: style).isEmpty
    }

    /// 协调器的轻量读取入口：不走完整 store 初始化（rehydrate 等重活）。
    static func loadPersistedJevSettings(defaults: UserDefaults = .standard) -> IOSJevSettings {
        if defaults === UserDefaults.standard {
            jevSnapshotLock.lock()
            defer { jevSnapshotLock.unlock() }
            if let jevPersistedSnapshot { return jevPersistedSnapshot }
            let loaded = decodePersistedJevSettings(defaults: defaults)
            jevPersistedSnapshot = loaded
            return loaded
        }
        return decodePersistedJevSettings(defaults: defaults)
    }

    // Only inherit a workspace host, never a relay URL, credentials, or query parameters.
    private static func voiceEndpoint(for settings: IOSJevSettings, defaults: UserDefaults, load: (String) -> String?) -> URL? {
        guard settings.apiStyle == .bailianSystemone else { return nil }
        if let host = DashScopeRealtimeWire.workspaceHost(readVoiceSettings(defaults: defaults).dashScopeVoice) {
            return settings.apiStyle.provider.normalizedEndpoint(host)
        }
        guard let raw = load(IOSCredentialSideTable.dashScopeRealtimeCredentials),
              let address = (try? JSONDecoder().decode([String: String].self, from: Data(raw.utf8)))?["baseUrl"],
              DashScopeRealtimeWire.officialBase(address), let host = URL(string: address)?.host?.lowercased(),
              host.hasSuffix(".maas.aliyuncs.com"), host.split(separator: ".").count == 5 else { return nil }
        return settings.apiStyle.provider.normalizedEndpoint(host)
    }

    private static func decodePersistedJevSettings(defaults: UserDefaults, load: (String) -> String? = IOSCredentialSideTable.load) -> IOSJevSettings {
        guard let data = defaults.data(forKey: "app.amber.ios.jevSettings.v1"),
              var decoded = try? JSONDecoder().decode(IOSJevSettings.self, from: data) else {
            return IOSJevSettings()
        }
        decoded.bailianVoiceEndpoint = voiceEndpoint(for: decoded, defaults: defaults, load: load)
        return decoded
    }

    var remoteSyncStatus: IOSRemoteSyncStatus {
        if let data = defaults.data(forKey: remoteSyncStatusKey),
           let decoded = try? JSONDecoder().decode(IOSRemoteSyncStatus.self, from: data) {
            return decoded
        }
        return IOSRemoteSyncStatus()
    }

    func updateRemoteSyncStatus(_ transform: (inout IOSRemoteSyncStatus) -> Void) {
        var status = remoteSyncStatus
        transform(&status)
        if let data = try? JSONEncoder().encode(status) {
            defaults.set(data, forKey: remoteSyncStatusKey)
        }
    }

    func recordRemoteUpload(snapshot: IOSRemoteSnapshot, preview: IOSSyncPreview) {
        updateRemoteSyncStatus { status in
            status.lastUploadAt = Self.currentEpochMillis()
            status.setRemoteRevision(snapshot.remoteRevision, for: snapshot.provider)
            status.deviceLabel = preview.manifest.deviceLabel
            status.lastBackupVersionName = preview.manifest.appVersionName
            status.lastBackupVersionCode = preview.manifest.appVersionCode
            status.lastError = ""
        }
    }

    func recordRemoteDownload(snapshot: IOSRemoteSnapshot, preview: IOSSyncPreview) {
        updateRemoteSyncStatus { status in
            status.lastDownloadAt = Self.currentEpochMillis()
            status.setRemoteRevision(snapshot.remoteRevision, for: snapshot.provider)
            status.deviceLabel = preview.manifest.deviceLabel
            status.lastBackupVersionName = preview.manifest.appVersionName
            status.lastBackupVersionCode = preview.manifest.appVersionCode
            status.lastError = ""
        }
    }

    func recordLocalRestore(preview: IOSSyncPreview) {
        updateRemoteSyncStatus { status in
            status.lastDownloadAt = Self.currentEpochMillis()
            status.deviceLabel = preview.manifest.deviceLabel
            status.lastBackupVersionName = preview.manifest.appVersionName
            status.lastBackupVersionCode = preview.manifest.appVersionCode
            status.lastError = ""
        }
    }

    func recordRemoteSyncError(_ error: Error) {
        updateRemoteSyncStatus { status in
            status.lastError = error.localizedDescription
        }
    }

    func setMemoryRuntimeEnabled(core: Bool? = nil, shortTerm: Bool? = nil, longTerm: Bool? = nil) {
        let runtime = snapshot.agentRuntime
        restoreSnapshot(
            IosSettingsMutations.shared.setMemoryRuntimeEnabled(
                settings: snapshot,
                enableCoreMemory: core ?? runtime.enableCoreMemory,
                enableShortTermMemory: shortTerm ?? runtime.enableShortTermMemory,
                enableLongTermMemory: longTerm ?? runtime.enableLongTermMemory
            )
        )
    }

    func setMemoryExtractionSettings(enabled: Bool? = nil, runOnlyOnCharging: Bool? = nil) {
        let worker = snapshot.agentRuntime.memoryWorker
        restoreSnapshot(
            IosSettingsMutations.shared.setMemoryExtractionSettings(
                settings: snapshot,
                enabled: enabled.map { KotlinBoolean(value: $0) },
                runOnlyOnCharging: runOnlyOnCharging ?? worker.runOnlyOnCharging
            )
        )
    }

    func setMemoryDreamSettings(maintenanceEnabled: Bool? = nil, modelEnabled: Bool? = nil) {
        restoreSnapshot(
            IosSettingsMutations.shared.setMemoryDreamSettings(
                settings: snapshot,
                maintenanceEnabled: maintenanceEnabled.map { KotlinBoolean(value: $0) },
                modelEnabled: modelEnabled.map { KotlinBoolean(value: $0) }
            )
        )
    }

    func setAgentSoulMarkdown(_ markdown: String) {
        restoreSnapshot(
            IosSettingsMutations.shared.setAgentSoulMarkdown(settings: snapshot, markdown: markdown)
        )
    }

    private static func currentEpochMillis() -> Int64 {
        Int64(Date().timeIntervalSince1970 * 1000)
    }

    private static func decodeSettings(_ json: String) throws -> Settings {
        // decode 现已声明 @Throws：损坏的 settings JSON 会作为 NSError 抛出，
        // 交给上层 try? 回退默认配置，而不是在 Kotlin/Native 边界终止进程。
        try IosSettingsJsonBridge.shared.decode(json: json)
    }

    // MARK: - Council seats write-back

    /// User-customized council seats (persisted to UserDefaults as JSON).
    /// Each seat: [seatId, name, role, modelId, runnerType].
    var savedCouncilSeats: [[String: String]] {
        get { (defaults.array(forKey: seatsKey) as? [[String: String]]) ?? [] }
        set { defaults.set(newValue, forKey: seatsKey) }
    }

    /// Add a council seat to persistent storage.
    ///
    /// [Slice 4] Now merges into the live snapshot via
    /// `IosSettingsMutations.addCouncilSeat` (shared/IosSettingsMutations.kt:42)
    /// and persists the WHOLE snapshot via `restoreSnapshot` — so the seat
    /// survives restart as a real `agentRuntime.modelCouncil.defaultSeats`
    /// entry, not just a side-channel UserDefaults row. The legacy
    /// `savedCouncilSeats` mirror is kept in sync for any reader still on it.
    func addCouncilSeat(name: String, role: String, modelId: String, runnerType: String = "provider") {
        let seatId = UUID().uuidString
        // [Slice 4] The KMP side (IosSettingsMutations.addCouncilSeat) calls
        // kotlin.uuid.Uuid.parse(modelId), which on an invalid Uuid throws —
        // but the ObjC bridge marks the call non-throwing, so it would CRASH
        // rather than throw. Guard BEFORE calling: only run the real snapshot
        // merge when modelId is a valid Uuid. Otherwise fall back to the
        // legacy mirror only (honest: no fake seat in the snapshot).
        var mergedIntoSnapshot = false
        if UUID(uuidString: modelId) != nil {
            let merged = IosSettingsMutations.shared.addCouncilSeat(
                settings: snapshot,
                seatId: seatId,
                name: name,
                role: role,
                modelId: modelId,
                runnerType: runnerType,
                systemPrompt: "",
                outputBudgetChars: 4096
            )
            restoreSnapshot(merged)
            mergedIntoSnapshot = true
        }
        var seats = savedCouncilSeats
        seats.append([
            "seatId": seatId,
            "name": name,
            "role": role,
            "modelId": modelId,
            "runnerType": runnerType,
            "mergedIntoSnapshot": mergedIntoSnapshot ? "true" : "false",
        ])
        savedCouncilSeats = seats
    }

    /// Remove a council seat by index.
    ///
    /// [Slice 4] Removes from BOTH the snapshot (via
    /// `IosSettingsMutations.removeCouncilSeat`, matching by seatId) and the
    /// legacy mirror, so a delete survives restart. Seats added before Slice 4
    /// (mirror-only) are also cleared from the mirror.
    func removeCouncilSeat(at index: Int) {
        var seats = savedCouncilSeats
        guard index >= 0 && index < seats.count else { return }
        let removed = seats.remove(at: index)
        savedCouncilSeats = seats
        if let seatId = removed["seatId"] {
            let merged = IosSettingsMutations.shared.removeCouncilSeat(
                settings: snapshot,
                seatId: seatId
            )
            restoreSnapshot(merged)
        }
    }

    // MARK: - Custom models write-back

    private let modelsKey = "app.amber.ios.customModels"

    /// User-customized model entries (persisted to UserDefaults).
    var savedCustomModels: [[String: String]] {
        get { (defaults.array(forKey: modelsKey) as? [[String: String]]) ?? [] }
        set { defaults.set(newValue, forKey: modelsKey) }
    }

    /// Add a custom model to persistent storage.
    ///
    /// [Slice 4] Now merges a real ProviderSetting.OpenAI (containing the model)
    /// into `snapshot.providers` via `IosSettingsMutations.buildOpenAIProvider`
    /// + `addProvider`, then `restoreSnapshot` (full JSON persist). The model
    /// survives restart as a real provider entry. The legacy `savedCustomModels`
    /// mirror is kept in sync (records the KMP providerId for removal) for
    /// backward-compatible readers.
    func addCustomModel(name: String, modelId: String, providerName: String = "") {
        let provider = IosSettingsMutations.shared.buildOpenAIProvider(
            name: providerName.isEmpty ? name : providerName,
            apiKey: "",
            baseUrl: "https://api.openai.com/v1",
            modelName: name,
            modelId: modelId
        )
        let merged = IosSettingsMutations.shared.addProvider(settings: snapshot, provider: provider)
        restoreSnapshot(merged)
        var models = savedCustomModels
        models.append([
            "id": UUID().uuidString,
            "name": name,
            "modelId": modelId,
            "providerName": providerName,
            // KMP-side provider Uuid (string) so removeCustomModel can filter
            // it out of snapshot.providers by id.
            "providerId": providerIdString(from: provider),
        ])
        savedCustomModels = models
    }

    /// Remove a custom model by index.
    ///
    /// [Slice 4] Removes from BOTH the snapshot (via
    /// `IosSettingsMutations.removeProvider`, by the providerId recorded at add
    /// time) and the legacy mirror, so the delete survives restart.
    func removeCustomModel(at index: Int) {
        var models = savedCustomModels
        guard index >= 0 && index < models.count else { return }
        let removed = models[index]
        if let providerId = removed["providerId"],
           snapshot.providers.contains(where: { $0.id.description() == providerId }) {
            _ = removeProvider(providerId: providerId)
            return
        }
        models.remove(at: index)
        savedCustomModels = models
    }

    // MARK: - Provider (Settings.providers) write-back

    /// Write an API key onto the provider identified by [providerId] inside the
    /// real `Settings.providers` snapshot, then persist. Works for OpenAI,
    /// Claude, and Google subtypes. The key now lives inside the ProviderSetting
    /// itself (Android model) rather than a separate iOS per-provider Keychain
    /// slot — so the chat chain can read it directly when resolving the current
    /// model's provider. Returns the provider that was updated, if found.
    @discardableResult
    func updateProviderApiKey(providerId: String, apiKey: String) -> ProviderSetting? {
        let merged = IosSettingsMutations.shared.updateProviderApiKey(
            settings: snapshot, providerId: providerId, apiKey: apiKey
        )
        guard restoreSnapshot(merged) else { return nil }
        return snapshot.providers.first { $0.id.description() == providerId }
    }

    /// The provider form submits endpoint and credentials as one configuration.
    @discardableResult
    func updateProviderConfiguration(
        providerId: String, name: String, enabled: Bool, apiKey: String,
        baseUrl: String, chatCompletionsPath: String, useResponseApi: Bool, promptCaching: Bool
    ) -> Bool {
        var proposed = IosSettingsMutations.shared.updateProviderBasics(
            settings: snapshot, providerId: providerId, name: name, enabled: enabled
        )
        proposed = IosSettingsMutations.shared.updateProviderApiKey(
            settings: proposed, providerId: providerId, apiKey: apiKey
        )
        proposed = IosSettingsMutations.shared.updateProviderEndpoint(
            settings: proposed, providerId: providerId, baseUrl: baseUrl,
            chatCompletionsPath: chatCompletionsPath, useResponseApi: useResponseApi, promptCaching: promptCaching
        )
        return restoreSnapshot(proposed)
    }

    @discardableResult
    func updateProviderBasics(providerId: String, name: String, enabled: Bool) -> ProviderSetting? {
        let merged = IosSettingsMutations.shared.updateProviderBasics(
            settings: snapshot,
            providerId: providerId,
            name: name,
            enabled: enabled
        )
        restoreSnapshot(merged)
        return merged.providers.first { ($0.id.description() as String) == providerId }
    }

    @discardableResult
    func updateProviderEndpoint(
        providerId: String,
        baseUrl: String,
        chatCompletionsPath: String,
        useResponseApi: Bool,
        promptCaching: Bool
    ) -> ProviderSetting? {
        let merged = IosSettingsMutations.shared.updateProviderEndpoint(
            settings: snapshot,
            providerId: providerId,
            baseUrl: baseUrl,
            chatCompletionsPath: chatCompletionsPath,
            useResponseApi: useResponseApi,
            promptCaching: promptCaching
        )
        restoreSnapshot(merged)
        return merged.providers.first { ($0.id.description() as String) == providerId }
    }

    /// Sets the OpenAI auth mode. Coding Plan modes pin the official coding
    /// base URL. Codex OAuth only flips authMode; the request path still
    /// overrides endpoint at call time.
    @discardableResult
    func setOpenAIAuthMode(providerId: String, authMode: OpenAIAuthMode) -> ProviderSetting? {
        let merged = IosSettingsMutations.shared.setOpenAIAuthMode(
            settings: snapshot,
            providerId: providerId,
            authMode: authMode
        )
        restoreSnapshot(merged)
        return merged.providers.first { ($0.id.description() as String) == providerId }
    }

    /// Sets the Google auth mode. Antigravity OAuth pins the cloudcode-pa base
    /// URL; switching back to API_KEY restores the generative-language default
    /// only when the URL is still the pinned OAuth URL.
    @discardableResult
    func setGoogleAuthMode(providerId: String, authMode: GoogleAuthMode) -> ProviderSetting? {
        let merged = IosSettingsMutations.shared.setGoogleAuthMode(
            settings: snapshot,
            providerId: providerId,
            authMode: authMode
        )
        restoreSnapshot(merged)
        return merged.providers.first { ($0.id.description() as String) == providerId }
    }

    /// Replace the chat-typed models on provider [providerId]. Each entry is
    /// (modelId, displayName). Non-chat models are preserved. Persists to snapshot.
    @discardableResult
    func updateProviderChatModels(providerId: String, models: [(modelId: String, displayName: String)]) -> ProviderSetting? {
        let pairs = models.map {
            KotlinPair(first: $0.modelId as NSString, second: $0.displayName as NSString)
        }
        let merged = IosSettingsMutations.shared.updateProviderChatModels(
            settings: snapshot, providerId: providerId, modelIds: pairs
        )
        guard restoreSnapshot(merged) else { return nil }
        return snapshot.providers.first { ($0.id.description() as String) == providerId }
    }

    @discardableResult
    func adoptGrokOAuthChatCatalog(
        providerId: String,
        models: [(modelId: String, displayName: String)],
        dropModelIds: [String]
    ) -> ProviderSetting? {
        let pairs = models.map {
            KotlinPair(first: $0.modelId as NSString, second: $0.displayName as NSString)
        }
        let merged = IosSettingsMutations.shared.adoptGrokOAuthChatCatalog(
            settings: snapshot,
            providerId: providerId,
            catalog: pairs,
            dropModelIds: dropModelIds
        )
        restoreSnapshot(merged)
        return merged.providers.first { ($0.id.description() as String) == providerId }
    }

    /// Merge discovered chat models without deleting private/manual models or
    /// replacing existing model UUIDs and metadata.
    @discardableResult
    func mergeProviderChatModels(providerId: String, models: [(modelId: String, displayName: String)]) -> ProviderSetting? {
        let pairs = models.map {
            KotlinPair(first: $0.modelId as NSString, second: $0.displayName as NSString)
        }
        let merged = IosSettingsMutations.shared.mergeProviderChatModels(
            settings: snapshot,
            providerId: providerId,
            modelIds: pairs
        )
        restoreSnapshot(merged)
        return merged.providers.first { ($0.id.description() as String) == providerId }
    }

    @discardableResult
    func mergeCodexModels(providerId: String, discovered: [(modelId: String, displayName: String)]) -> ProviderSetting? {
        _ = mergeProviderChatModels(providerId: providerId, models: discovered.filter {
            !IOSCodexModelCatalog.isImageModelID($0.modelId)
        })
        for model in IOSCodexModelCatalog.models(discovered: discovered) where model.type == .image {
            _ = upsertProviderImageModel(providerId: providerId, modelId: model.modelId, displayName: model.displayName)
        }
        return snapshot.providers.first { $0.id.description() == providerId }
    }

    /// Upserts an IMAGE model while preserving existing UUIDs and user metadata.
    @discardableResult
    func upsertProviderImageModel(providerId: String, modelId: String, displayName: String) -> ProviderSetting? {
        let merged = IosSettingsMutations.shared.upsertProviderImageModel(
            settings: snapshot,
            providerId: providerId,
            modelId: modelId,
            displayName: displayName
        )
        restoreSnapshot(merged)
        return merged.providers.first { ($0.id.description() as String) == providerId }
    }

    /// Switch an existing provider between OpenAI-compatible and Anthropic-compatible
    /// subtypes, preserving id/name/base URL/key/models. Persists to snapshot.
    @discardableResult
    func switchProviderProtocol(providerId: String, protocolOption: ProviderProtocolOption) -> ProviderSetting? {
        let before = snapshot
        let merged = IosSettingsMutations.shared.convertProviderProtocol(
            settings: before,
            providerId: providerId,
            target: protocolOption.rawValue
        )
        restoreSnapshot(merged)
        return merged.providers.first { ($0.id.description() as String) == providerId }
    }

    @discardableResult
    func upsertProviderChatModel(
        providerId: String,
        modelUuid: String?,
        modelId: String,
        displayName: String,
        contextWindowTokens: Int?,
        modelType: ModelType,
        inputModalities: [Modality] = [.text],
        manualAbilities: [ModelAbility]? = nil,
        headers: [(name: String, value: String)]
    ) -> ProviderSetting? {
        let pairs = headers.map {
            KotlinPair(first: $0.name as NSString, second: $0.value as NSString)
        }
        let merged = IosSettingsMutations.shared.upsertProviderChatModel(
            settings: snapshot,
            providerId: providerId,
            modelUuid: modelUuid,
            modelId: modelId,
            displayName: displayName,
            contextWindowTokens: contextWindowTokens.map { KotlinInt(value: Int32($0)) },
            modelType: modelType,
            inputModalities: inputModalities,
            headerPairs: pairs,
            manualAbilities: manualAbilities
        )
        guard restoreSnapshot(merged) else { return nil }
        return snapshot.providers.first { ($0.id.description() as String) == providerId }
    }

    @discardableResult
    func removeProviderChatModel(providerId: String, modelUuid: String) -> ProviderSetting? {
        let merged = IosSettingsMutations.shared.removeProviderChatModel(
            settings: snapshot,
            providerId: providerId,
            modelUuid: modelUuid
        )
        guard restoreSnapshot(merged) else { return nil }
        return snapshot.providers.first { ($0.id.description() as String) == providerId }
    }

    /// Set the global current chat model by model UUID string. Persists to snapshot.
    func setCurrentChatModelId(_ modelId: String) {
        let merged = IosSettingsMutations.shared.setChatModelId(settings: snapshot, modelId: modelId)
        restoreSnapshot(merged)
    }

    /// Select the default chat model in both the global slot and active assistant.
    /// The dedicated composer selection remains assistant-scoped.
    func selectChatModelAsDefault(_ modelId: String) {
        let selected = IosSettingsMutations.shared.setCurrentAssistantChatModelId(settings: snapshot, modelId: modelId)
        let merged = IosSettingsMutations.shared.setChatModelId(settings: selected, modelId: modelId)
        restoreSnapshot(merged)
    }

    /// Set the current assistant's chat model and carry per-model reasoning
    /// memory across the switch, matching Android's chat-surface behavior.
    func setCurrentAssistantChatModelId(_ modelId: String) {
        let merged = IosSettingsMutations.shared.setCurrentAssistantChatModelId(settings: snapshot, modelId: modelId)
        restoreSnapshot(merged)
    }

    func currentAssistantReasoningLevels() -> [ReasoningLevel] {
        IosSettingsMutations.shared.currentAssistantReasoningLevels(settings: snapshot)
    }

    /// ChatView 每次重算都会读（流式期间约 20 次/秒），而 Kotlin 侧要做模型能力正则匹配；
    /// 快照每次变更都会整体替换，按对象身份缓存即可。
    @ObservationIgnored private var reasoningLevelCache: (snapshot: Settings, level: ReasoningLevel)?

    func currentAssistantReasoningLevel() -> ReasoningLevel {
        if let cache = reasoningLevelCache, cache.snapshot === snapshot { return cache.level }
        let level = IosSettingsMutations.shared.currentAssistantReasoningLevel(settings: snapshot)
        reasoningLevelCache = (snapshot, level)
        return level
    }

    func updateCurrentAssistantReasoningLevel(_ level: ReasoningLevel) {
        let merged = IosSettingsMutations.shared.updateCurrentAssistantReasoningLevel(
            settings: snapshot,
            reasoningLevel: level
        )
        restoreSnapshot(merged)
    }

    /// Auxiliary-task model slots. Pass a model UUID string to set, or "" to clear
    /// (clearing falls back to the current chat model at run time).
    func setOcrModelId(_ modelId: String) {
        restoreSnapshot(IosSettingsMutations.shared.setOcrModelId(settings: snapshot, modelId: modelId))
    }

    func setTitleModelId(_ modelId: String) {
        restoreSnapshot(IosSettingsMutations.shared.setTitleModelId(settings: snapshot, modelId: modelId))
    }

    func setSuggestionModelId(_ modelId: String) {
        restoreSnapshot(IosSettingsMutations.shared.setSuggestionModelId(settings: snapshot, modelId: modelId))
    }

    func setCompressModelId(_ modelId: String) {
        restoreSnapshot(IosSettingsMutations.shared.setCompressModelId(settings: snapshot, modelId: modelId))
    }

    func setImageGenerationModelId(_ modelId: String) {
        restoreSnapshot(IosSettingsMutations.shared.setImageGenerationModelId(settings: snapshot, modelId: modelId))
    }

    /// Add a new provider (already-constructed ProviderSetting) and persist.
    /// Returns the added provider so callers can read its generated id.
    @discardableResult
    func addProvider(_ provider: ProviderSetting) -> ProviderSetting {
        let merged = IosSettingsMutations.shared.addProvider(settings: snapshot, provider: provider)
        restoreSnapshot(merged)
        return provider
    }

    func canRemoveProvider(providerId: String) -> Bool {
        snapshot.providers.contains { $0.id.description() == providerId }
            && !IosSettingsMutations.shared.isDefaultProvider(id: providerId)
    }

    /// Delete a user-created provider and its credential. Bundled providers are immutable.
    @discardableResult
    func removeProvider(providerId: String) -> Bool {
        guard canRemoveProvider(providerId: providerId) else { return false }

        let genericCredentialRefs = genericCredentialRefs(stableId: providerId)
        let merged = IosSettingsMutations.shared.removeProvider(settings: snapshot, id: providerId)
        guard !merged.providers.contains(where: { $0.id.description() == providerId }) else {
            return false
        }

        guard restoreSnapshot(merged) else { return false }
        _ = deleteCredential(IOSCredentialSideTable.providerApiKey(providerId: providerId))
        // Provider-scoped OAuth and request-header credentials are separate from
        // the Settings JSON. Remove every store keyed by this provider id so a
        // deleted provider cannot leave usable credentials or header secrets
        // behind in Keychain/UserDefaults.
        magpieRoutes.save(nil, id: providerId)
        IOSCodexAuthStore.clear(providerId: providerId)
        IOSChatGptSiwcAuthStore.clearAll(providerId: providerId)
        IOSGrokOAuthClients.logout(providerId: providerId)
        IOSGrokOAuthAuthStore.clearBackup(providerId: providerId)
        IOSGrokWebAuthStore.clear(providerId: providerId)
        IOSAntigravityOAuthClients.logout(providerId: providerId)
        IOSProviderRequestHeaderStore.save(providerId: providerId, userAgent: nil, extra: [])
        genericCredentialRefs.forEach { IOSCredentialSideTable.delete(key: $0) }
        savedCustomModels.removeAll { $0["providerId"] == providerId }
        return true
    }

    /// Execution-path provider resolution that mirrors chat (the canonical store
    /// the formal Provider UI writes and chat reads): resolves the current chat
    /// model's provider — a full `ProviderSetting` with the real apiKey
    /// (rehydrated from the Keychain side-table) and the user's selected sealed
    /// type. Agent surfaces (SubAgent / Council / Board) should call this instead
    /// of the legacy `ProviderRegistryStore`, which returns a key-LESS provider
    /// and ignores the selected model (the dual-source bug). Returns nil when no
    /// usable current model/provider is configured.
    func resolveCurrentProviderSetting() -> ProviderSetting? {
        guard let model = snapshot.getCurrentChatModel() else { return nil }
        return model.findProvider(providers: snapshot.providers, checkOverwrite: true)
    }

    /// The wire model id of the current chat model (e.g. "gpt-4o"), or "" when
    /// none is selected. Pairs with `resolveCurrentProviderSetting()`.
    func resolveCurrentModelId() -> String {
        snapshot.getCurrentChatModel()?.modelId ?? ""
    }

    /// Resolve the configured model and provider for a board Deep Read run.
    /// A chat model offered for selection in pickers, resolved from the shared
    /// snapshot across ALL configured providers — the canonical source the formal
    /// Provider UI writes. Replaces ProviderRegistryStore.selectedProvider.models
    /// (which only saw a single provider's models).
    struct ChatModelOption: Identifiable, Equatable {
        let id: String          // hex-dash UUID of the model
        let modelId: String     // wire id (e.g. "gpt-4o")
        let displayName: String
        let providerName: String
    }

    /// All chat models across every configured provider in the shared snapshot,
    /// de-duplicated by model UUID. Pickers (Board / Council seat / etc.) should
    /// use this instead of the legacy registry's single-provider model list.
    func availableChatModels(keeping selected: Set<String> = []) -> [ChatModelOption] {
        _ = revision
        var seen = Set<String>()
        var options: [ChatModelOption] = []
        for provider in snapshot.providers {
            let hidden = hiddenModelIDs[provider.id.description()] ?? []
            for model in provider.models where model.type == ModelType.chat {
                let wire = model.modelId.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !wire.isEmpty else { continue }
                let hexId = model.id.toHexDashString()
                guard !hidden.contains(model.modelId) || selected.contains(hexId) else { continue }
                guard seen.insert(hexId).inserted else { continue }
                let display = model.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
                options.append(ChatModelOption(
                    id: hexId,
                    modelId: wire,
                    displayName: display.isEmpty ? wire : display,
                    providerName: provider.name
                ))
            }
        }
        return options
    }

    func syncLegacySettingsStoreForCurrentChat(_ settingsStore: SettingsStore) {
        guard let model = snapshot.getCurrentChatModel(),
              let provider = model.findProvider(providers: snapshot.providers, checkOverwrite: true) else {
            return
        }
        if settingsStore.modelId != model.modelId {
            settingsStore.modelId = model.modelId
        }
        if let openAI = provider as? ProviderSetting.OpenAI {
            if settingsStore.baseUrl != openAI.baseUrl {
                settingsStore.baseUrl = openAI.baseUrl
            }
            settingsStore.apiKey = openAI.apiKey
        } else if let claude = provider as? ProviderSetting.Claude {
            if settingsStore.baseUrl != claude.baseUrl {
                settingsStore.baseUrl = claude.baseUrl
            }
            settingsStore.apiKey = claude.apiKey
        } else if let google = provider as? ProviderSetting.Google {
            if settingsStore.baseUrl != google.baseUrl {
                settingsStore.baseUrl = google.baseUrl
            }
            // Antigravity OAuth carries no apiKey — legacy readers must use the
            // ChatProviderConfiguration credential gate, not this projection.
            settingsStore.apiKey = google.apiKey
        }
    }

    // MARK: - Custom search providers write-back

    private let searchProvidersKey = "app.amber.ios.customSearchProviders"

    /// User-customized search provider entries (persisted to UserDefaults).
    var savedSearchProviders: [[String: String]] {
        get { searchProviderMirror }
        set {
            guard searchProviderMirror != newValue else { return }
            defaults.set(newValue, forKey: searchProvidersKey)
            searchProviderMirror = newValue
            revision &+= 1
        }
    }

    /// Settings owns the service list; the local mirror only supplies custom names.
    /// Backups intentionally omit that mirror, so management must not depend on it.
    var configuredSearchProviders: [IOSConfiguredSearchProvider] {
        let names = Dictionary(savedSearchProviders.compactMap { entry -> (String, String)? in
            guard let id = entry["serviceId"], let name = entry["name"], !name.isEmpty else { return nil }
            return (id, name)
        }, uniquingKeysWith: { _, latest in latest })
        let enabledIds = Set(snapshot.searchEnabledServiceIds.map { $0.description() })
        return snapshot.searchServices.enumerated().map { index, service in
            let id = service.id.description()
            let providerType = SearchProviderType(service: service)
            let isFreeAggregate = service is SearchServiceOptions.BingLocalOptions
            return IOSConfiguredSearchProvider(
                id: id,
                index: index,
                name: isFreeAggregate ? IOSFreeSearchAggregator.providerName : (names[id] ?? providerType?.title ?? "搜索服务"),
                typeLabel: providerType?.serialName ?? String(describing: type(of: service)),
                enabled: enabledIds.contains(id),
                selected: Int(snapshot.searchServiceSelected) == index,
                isFreeAggregate: isFreeAggregate
            )
        }
    }

    /// Add a custom search provider to persistent storage.
    ///
    /// [Slice 4] Now merges a real SearchServiceOptions subtype (built by
    /// `IosSettingsMutations.buildSearchService`) into `snapshot.searchServices`
    /// via `addSearchServiceAndSelect`, then `restoreSnapshot`. Survives
    /// restart and immediately becomes the selected/enabled iOS search route.
    func addSearchProvider(name: String, apiKey: String = "", serviceType: String = "") {
        let service = IosSettingsMutations.shared.buildSearchService(
            serviceType: serviceType.isEmpty ? "tavily" : serviceType,
            apiKey: apiKey
        )
        let merged = IosSettingsMutations.shared.addSearchServiceAndSelect(settings: snapshot, service: service)
        guard restoreSnapshot(merged) else { return }
        var providers = savedSearchProviders
        providers.append([
            "id": UUID().uuidString,
            "name": name,
            // Scheme B: never persist the real apiKey in the legacy mirror
            // (full Settings JSON is already redacted by restoreSnapshot). The
            // real key lives in the in-memory snapshot; the mirror is a
            // structural record only. (parity with IOSCredentialRedactor.)
            "apiKey": IOSCredentialRedactor.mask,
            "serviceType": serviceType,
            // KMP-side search service Uuid (string) for removal.
            "serviceId": searchServiceIdString(from: service),
        ])
        savedSearchProviders = providers
    }

    /// Remove a custom search provider by index.
    ///
    /// [Slice 4] Removes from BOTH snapshot (via removeSearchService by id) and
    /// the legacy mirror.
    func removeSearchProvider(at index: Int) {
        var providers = savedSearchProviders
        guard index >= 0 && index < providers.count else { return }
        let removed = providers.remove(at: index)
        if let serviceId = removed["serviceId"] {
            removeSearchProvider(serviceId: serviceId)
        } else {
            savedSearchProviders = providers
        }
    }

    @discardableResult
    func removeSearchProvider(serviceId: String) -> Bool {
        if snapshot.searchServices.contains(where: { $0.id.description() == serviceId }) {
            let merged = IosSettingsMutations.shared.removeSearchService(settings: snapshot, id: serviceId)
            guard restoreSnapshot(merged) else { return false }
        }
        savedSearchProviders = savedSearchProviders.filter { $0["serviceId"] != serviceId }
        return true
    }

    func selectSearchProvider(serviceId: String) {
        guard let index = snapshot.searchServices.firstIndex(where: { $0.id.description() == serviceId }) else { return }
        let merged = IosSettingsMutations.shared.selectSearchService(settings: snapshot, index: Int32(index))
        restoreSnapshot(merged)
    }

    func setEnableWebSearch(_ enabled: Bool) {
        let merged = IosSettingsMutations.shared.setEnableWebSearch(settings: snapshot, enabled: enabled)
        restoreSnapshot(merged)
    }

    func setSearchBuiltinDuckDuckGoEnabled(_ enabled: Bool) {
        let merged = IosSettingsMutations.shared.setSearchBuiltinDuckDuckGoEnabled(settings: snapshot, enabled: enabled)
        restoreSnapshot(merged)
    }

    func setSearchBuiltinBingEnabled(_ enabled: Bool) {
        let merged = IosSettingsMutations.shared.setSearchBuiltinBingEnabled(settings: snapshot, enabled: enabled)
        restoreSnapshot(merged)
    }

    func setSearchBuiltinJinaEnabled(_ enabled: Bool) {
        let merged = IosSettingsMutations.shared.setSearchBuiltinJinaEnabled(settings: snapshot, enabled: enabled)
        restoreSnapshot(merged)
    }

    func setSearchBuiltinWikipediaEnabled(_ enabled: Bool) {
        let merged = IosSettingsMutations.shared.setSearchBuiltinWikipediaEnabled(settings: snapshot, enabled: enabled)
        restoreSnapshot(merged)
    }

    func setSearchBuiltinHackerNewsEnabled(_ enabled: Bool) {
        let merged = IosSettingsMutations.shared.setSearchBuiltinHackerNewsEnabled(settings: snapshot, enabled: enabled)
        restoreSnapshot(merged)
    }

    func setSearchGoogleWebViewFallbackEnabled(_ enabled: Bool) {
        let merged = IosSettingsMutations.shared.setSearchGoogleWebViewFallbackEnabled(settings: snapshot, enabled: enabled)
        restoreSnapshot(merged)
    }

    func setSearchResultSize(_ size: Int) {
        let merged = IosSettingsMutations.shared.setSearchResultSize(settings: snapshot, size: Int32(min(max(size, 1), 10)))
        restoreSnapshot(merged)
    }

    func moveSearchProvider(fromIndex: Int, toIndex: Int) {
        let merged = IosSettingsMutations.shared.moveSearchService(
            settings: snapshot,
            fromIndex: Int32(fromIndex),
            toIndex: Int32(toIndex)
        )
        restoreSnapshot(merged)
    }

    func setSearchProviderEnabled(serviceId: String, enabled: Bool) {
        let merged = IosSettingsMutations.shared.setSearchServiceEnabled(
            settings: snapshot,
            id: serviceId,
            enabled: enabled
        )
        restoreSnapshot(merged)
    }

    // MARK: - Custom TTS engines write-back

    private let ttsEnginesKey = "app.amber.ios.customTtsEngines"

    var savedTtsEngines: [[String: String]] {
        get { (defaults.array(forKey: ttsEnginesKey) as? [[String: String]]) ?? [] }
        set { defaults.set(newValue, forKey: ttsEnginesKey) }
    }

    /// [Slice 4] Now merges a real TTSProviderSetting.OpenAI into
    /// `snapshot.ttsProviders` via `buildOpenAITtsProvider` + `addTtsProvider`,
    /// then `restoreSnapshot`. Survives restart. Only engineType == "openai"
    /// builds a real provider; other types fall back to legacy mirror only
    /// with honest UI labels.
    func addTtsEngine(name: String, engineType: String, apiKey: String = "", model: String = "") {
        if engineType.lowercased() == "openai" {
            let provider = IosSettingsMutations.shared.buildOpenAITtsProvider(
                name: name,
                apiKey: apiKey,
                model: model.isEmpty ? "gpt-4o-mini-tts" : model
            )
            let merged = IosSettingsMutations.shared.addTtsProvider(settings: snapshot, provider: provider)
            guard restoreSnapshot(merged) else { return }
            var engines = savedTtsEngines
            engines.append([
                "id": UUID().uuidString,
                "name": name,
                "engineType": engineType,
                // Scheme B: never persist the real apiKey in the legacy mirror.
                "apiKey": IOSCredentialRedactor.mask,
                "model": model,
                // KMP-side TTS provider Uuid (string) for removal.
                "ttsId": ttsIdString(from: provider),
            ])
            savedTtsEngines = engines
        } else {
            // Non-OpenAI engine types aren't built from the iOS form in this
            // slice — legacy mirror only (honest fallback, no fake snapshot entry).
            var engines = savedTtsEngines
            engines.append([
                "id": UUID().uuidString,
                "name": name,
                "engineType": engineType,
                // Scheme B: never persist the real apiKey in the legacy mirror.
                "apiKey": IOSCredentialRedactor.mask,
                "model": model,
            ])
            savedTtsEngines = engines
        }
    }

    /// [Slice 4] Removes from BOTH snapshot (via removeTtsProvider by id) and
    /// the legacy mirror.
    func removeTtsEngine(at index: Int) {
        var engines = savedTtsEngines
        guard index >= 0 && index < engines.count else { return }
        let removed = engines.remove(at: index)
        if let ttsId = removed["ttsId"] {
            let merged = IosSettingsMutations.shared.removeTtsProvider(settings: snapshot, id: ttsId)
            guard restoreSnapshot(merged) else { return }
        }
        savedTtsEngines = engines
    }

    // MARK: - Voice & TTS credential helpers

    func loadVoiceCredential(key: String) -> String? {
        loadCredential(key)
    }

    @discardableResult
    func storeVoiceCredential(key: String, value: String) -> Bool {
        storeCredential(key, value)
    }

    @discardableResult
    func deleteVoiceCredential(key: String) -> Bool {
        deleteCredential(key)
    }

    func notifyVoiceSettingsChanged() {
        revision &+= 1
        guard jevSettings.apiStyle == .bailianSystemone,
              Self.voiceEndpoint(for: jevSettings, defaults: defaults, load: loadCredential) != jevSettings.bailianVoiceEndpoint else { return }
        var updated = jevSettings
        updated.bumpRevision()
        updateJevSettings(updated)
    }

    // MARK: - SubAgent role overrides write-back

    let subAgentOverridesKey = "app.amber.ios.subAgentOverrides"

    // MARK: - KMP id extraction (Slice 4)

    /// Extract the canonical Uuid string from a freshly-built KMP provider/
    /// service, so it can be recorded in the legacy mirror and used by the
    /// removeXxx path to filter it out of the snapshot on restart.
    private func providerIdString(from provider: ProviderSetting) -> String {
        provider.id.description()
    }

    private func searchServiceIdString(from service: SearchServiceOptions) -> String {
        service.id.description()
    }

    private func ttsIdString(from provider: TTSProviderSetting) -> String {
        provider.id.description()
    }

    private func genericCredentialRefs(stableId: String) -> [String] {
        // `IOSCredentialRedactor.arrayItemPath` 把数组项标成 `[<identity>#<index>]`
        // ——索引后缀是为了让两个同名项(例如两个都叫 X-Api-Key 的 header)不塌到
        // 同一条 side-table 路径。因此按稳定 ID 反查必须匹配到 `#` 为止:用
        // `"[\(stableId)]"` 对真实路径恒为 false,generic 条目会在删除后全部残留。
        let itemMarker = "[\(stableId)#"
        let json = IosSettingsJsonBridge.shared.encode(settings: snapshot)
        return IOSCredentialRedactor.activeCredentialPaths(in: json)
            .filter { $0.contains(itemMarker) }
            .map(IOSCredentialSideTable.settingsPath)
    }

}

struct IOSConfiguredSearchProvider: Identifiable, Equatable {
    let id: String
    let index: Int
    let name: String
    let typeLabel: String
    let enabled: Bool
    let selected: Bool
    let isFreeAggregate: Bool
}

extension IOSSharedSettingsStore: IOSSettingsSnapshotSource {}

extension IOSSharedSettingsStore {
    @discardableResult
    func repairCurrentChatModelIfNeeded(_ settingsStore: SettingsStore? = nil) -> Bool {
        if let currentModel = snapshot.getCurrentChatModel(),
           let provider = ChatProviderConfiguration.provider(for: currentModel, providers: snapshot.providers),
           ChatProviderConfiguration.issue(for: currentModel, provider: provider) == nil {
            if let settingsStore {
                syncLegacySettingsStoreForCurrentChat(settingsStore)
            }
            return false
        }

        let configuredProviders = ChatProviderConfiguration.configuredChatModels(in: snapshot.providers)
        guard configuredProviders.count == 1,
              let model = configuredProviders[0].models.first else {
            return false
        }
        selectChatModelAsDefault(model.id.description())
        if let settingsStore {
            syncLegacySettingsStoreForCurrentChat(settingsStore)
        }
        return true
    }
}
