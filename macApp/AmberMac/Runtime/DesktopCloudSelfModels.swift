import AppKit
import CryptoKit
import Foundation
@preconcurrency import GatewayCore
import Observation

/// String-keyed secret slot for the cloud device token. `IOSCredentialSideTable` in production,
/// a memory fake in tests/previews.
protocol DesktopCloudTokenStore: Sendable {
    func load(key: String) -> String?
    @discardableResult func store(key: String, value: String) -> Bool
    @discardableResult func delete(key: String) -> Bool
}

struct DesktopCloudKeychainTokens: DesktopCloudTokenStore {
    func load(key: String) -> String? { IOSCredentialSideTable.load(key: key) }
    @discardableResult func store(key: String, value: String) -> Bool {
        IOSCredentialSideTable.store(key: key, value: value)
    }
    @discardableResult func delete(key: String) -> Bool { IOSCredentialSideTable.delete(key: key) }
}

// MARK: - Remote config view model (never carries secret values)

/// The cloud's non-secret configuration status (`GET /v2/configuration`). `*Configured` flags
/// only say a secret exists; secret values are never read back.
struct DesktopCloudRemoteConfig: Equatable, Sendable {
    struct Model: Equatable, Sendable {
        var provider: String = ""
        var modelId: String = ""
        var baseURL: String = ""
        var keyConfigured = false
        var authMode: String = "apiKey"
        var siwcConfigured = false
    }
    struct Search: Equatable, Sendable {
        var sources: [String] = []
        var mode: String = "fallback"
        var exaKeyConfigured = false
        var braveKeyConfigured = false
    }
    var model = Model()
    var search = Search()
    /// Provider and effective endpoint reported by the running cloud model client.
    var mailModelDestination: String?
    /// Remote secret slot names the daemon reports as set (contract keys, e.g. "modelApiKey").
    var configuredSecrets: Set<String> = []
    var supportedModelProviders: [String] = []
    var supportedSearchSources: [String] = []
    /// Optimistic-lock counter (`expectedRevision` on the next write).
    var revision = 0
}

/// What the user may edit manually. Empty key fields mean "keep the stored value";
/// removing a secret is a separate explicit `deletes` action.
struct DesktopCloudConfigDraft: Equatable, Sendable {
    var modelProvider = "openai"
    var modelId = ""
    var modelBaseURL = ""
    var modelApiKey = ""
    var searchSources: [String] = []
    var searchMode = "fallback"
    var exaKey = ""
    var braveKey = ""
    var deletes: Set<String> = []
    var baseRevision = 0

    /// Conflict recovery: fields the user did not change since `base` (i.e. still equal to the
    /// snapshot the draft was built from) adopt the freshly-read remote values; edited fields
    /// stay. Returns the merged draft and the display names of fields taken from the fresh
    /// snapshot, so the UI can say exactly what moved.
    func mergedPreservingEdits(base: DesktopCloudRemoteConfig,
                               into fresh: DesktopCloudRemoteConfig) -> (draft: Self, adopted: [String]) {
        var merged = self
        var adopted: [String] = []
        // A typed key belongs to the destination shown when it was entered.
        // Keep that model section intact; otherwise a merge can send it to a different host.
        let hasModelCredentialAction = DesktopCloudSelfStore.realSecret(modelApiKey) != nil
            || deletes.contains("modelApiKey")
        if !hasModelCredentialAction, modelProvider == base.model.provider, merged.modelProvider != fresh.model.provider {
            merged.modelProvider = fresh.model.provider; adopted.append("服务商")
        }
        if !hasModelCredentialAction, modelId == base.model.modelId, merged.modelId != fresh.model.modelId {
            merged.modelId = fresh.model.modelId; adopted.append("模型标识")
        }
        if !hasModelCredentialAction, modelBaseURL == base.model.baseURL, merged.modelBaseURL != fresh.model.baseURL {
            merged.modelBaseURL = fresh.model.baseURL; adopted.append("接口地址")
        }
        if searchSources == base.search.sources, merged.searchSources != fresh.search.sources {
            merged.searchSources = fresh.search.sources; adopted.append("搜索来源")
        }
        if searchMode == base.search.mode, merged.searchMode != fresh.search.mode {
            merged.searchMode = fresh.search.mode; adopted.append("执行方式")
        }
        merged.baseRevision = fresh.revision
        return (merged, adopted)
    }
}

/// One apply call: non-secret fields plus the plaintext secrets the user chose to upload.
/// `includes*` decide whether the whole `configuration.model`/`configuration.search` objects go
/// in the envelope — the contract treats omitted objects as "keep current" (contract key names:
/// modelApiKey/exaApiKey/braveApiKey). Secrets exist only in memory and are sealed into the JWE.
struct DesktopCloudConfigApply: Equatable, Sendable {
    var config: DesktopCloudConfigDraft
    var includesModel = false
    var includesSearch = false
    var secrets: [String: String] = [:]
}

/// Result of one apply: the POST receipt confirms the write regardless of the follow-up read.
/// `config` is nil only when the receipt was accepted but the refresh GET failed — the apply
/// still took effect; the caller reports read-back failure separately from submit failure.
struct DesktopCloudApplyOutcome: Equatable, Sendable {
    var config: DesktopCloudRemoteConfig?
    /// Server-assigned revision of this write, from the receipt.
    var revision: Int
    var refreshed: Bool
}

/// The cloud configuration transport (`/v2/configuration`, JWE-sealed applies).
/// `DesktopCloudClientConfigSync` in production, a fake in tests. Secrets never appear in fetch results.
protocol DesktopCloudConfigSync: Sendable {
    func fetchConfig() async throws -> DesktopCloudRemoteConfig
    func applyConfig(_ request: DesktopCloudConfigApply, requestId: String) async throws -> DesktopCloudApplyOutcome
}

// MARK: - Local import catalog

/// What the Mac can offer the cloud, built from the real settings stores. No secret values are
/// loaded here — `hasAPIKey` only checks presence; values are read at confirm time.
struct DesktopCloudImportCatalog: Equatable, Sendable {
    struct ProviderItem: Equatable, Identifiable, Sendable {
        var id: UUID
        var name: String
        var kindTitle: String
        var baseURL: String
        var modelDisplay: String
        var hasAPIKey: Bool
        /// apiKey / plan providers can export a key; OAuth login state is device-bound and is not offered.
        var exportable: Bool
        /// The mapped cloud protocol is in the daemon's supported set (gemini is not).
        var supported: Bool
        /// True for the provider this Mac currently runs on — the import sheet preselects it.
        var selectedLocally: Bool
        var note: String?
        /// What the import UI may offer/select: a key-bearing local credential on a supported protocol.
        var selectable: Bool { exportable && supported }
    }
    struct SearchItem: Equatable, Identifiable, Sendable {
        var id: DesktopSearchService
        var title: String
        /// Cloud source names this local service maps to (free aggregates bing + duckduckgo).
        var cloudSources: [String]
        /// Remote secret slot fed by this service's key (contract credential names), if any.
        var secretKey: String?
        var hasAPIKey: Bool
        var supported: Bool
        var enabledLocally: Bool
    }
    var providers: [ProviderItem]
    var search: [SearchItem]
    var executionMode: DesktopSearchExecutionMode
    var resultCount: Int

    static let freeCloudSources = ["bing", "duckduckgo"]

    /// Local service → cloud sources; nil when the cloud has no such source.
    static func cloudSources(for service: DesktopSearchService) -> [String]? {
        switch service {
        case .free: freeCloudSources
        case .exa: ["exa"]
        case .brave: ["brave"]
        default: nil
        }
    }
}

/// The user's choices in the import sheet: one provider for the single cloud model slot,
/// plus any subset of cloud-supported search sources.
struct DesktopCloudImportPlan: Equatable, Sendable {
    var providerID: UUID?
    var searchServices: Set<DesktopSearchService> = []
    var searchMode: DesktopSearchExecutionMode = .sequentialFallback
    var deletes: Set<String> = []
}

