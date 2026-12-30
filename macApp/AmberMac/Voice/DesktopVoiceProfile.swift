import Foundation

// Shared TTS / Voice profile models live in `iosApp/iosApp/Voice/TtsEngineProfile.swift`
// (shared via macApp/project.yml). Keep macOS-facing typealiases and DesktopSettings accessors here.
typealias DesktopVoiceASRMode = IOSVoiceASRMode
typealias DesktopVoiceCallEngineMode = IOSVoiceCallEngineMode
typealias DesktopCodexVoiceAuthSlot = IOSCodexVoiceAuthSlot
typealias DesktopCodexVoiceAccountSummary = IOSCodexVoiceAccountSummary
typealias DesktopOpenAICompatibleProviderSummary = IOSOpenAICompatibleProviderSummary
typealias DesktopVoiceSettings = IOSVoiceSettings
typealias DesktopGeminiLiveConfiguration = IOSGeminiLiveConfiguration

private struct DesktopRealtimeCredentials: Codable {
    let apiKey: String
    let baseUrl: String
}

/// Keychain secret store seam for TTS/ASR keys so tests never hit the system Keychain.
protocol DesktopVoiceSecretStore: Sendable {
    func load(key: String) -> String?
    @discardableResult func store(key: String, value: String) -> Bool
    @discardableResult func delete(key: String) -> Bool
}

struct DesktopKeychainVoiceSecretStore: DesktopVoiceSecretStore {
    func load(key: String) -> String? { IOSCredentialSideTable.load(key: key) }
    @discardableResult func store(key: String, value: String) -> Bool { IOSCredentialSideTable.store(key: key, value: value) }
    @discardableResult func delete(key: String) -> Bool { IOSCredentialSideTable.delete(key: key) }
}

final class DesktopMemoryVoiceSecretStore: DesktopVoiceSecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: String] = [:]

    func load(key: String) -> String? {
        lock.withLock { storage[key] }
    }

    @discardableResult
    func store(key: String, value: String) -> Bool {
        guard !value.isEmpty else { return false }
        lock.withLock { storage[key] = value }
        return true
    }

    @discardableResult
    func delete(key: String) -> Bool {
        lock.withLock { _ = storage.removeValue(forKey: key) }
        return true
    }
}

extension TtsEngineProfile {
    func matchesManualService(provider: TtsProviderKind, baseUrl: String) -> Bool {
        guard linkedChatProviderId == nil, self.provider == provider else { return false }
        func endpoint(_ value: String) -> String {
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? provider.defaultBaseUrl : trimmed
        }
        return endpoint(self.baseUrl) == endpoint(baseUrl)
    }
}

extension DesktopSettings {
    static let voiceSettingsDefaultsKey = "app.amber.macos.voiceSettings.v1"

    func activeTtsProfile() -> TtsEngineProfile {
        let current = voiceSettings
        if current.activeTtsProfileId != TtsEngineProfile.systemProfileId,
           let matched = current.profiles.first(where: { $0.id == current.activeTtsProfileId }) {
            return matched
        }
        return TtsEngineProfile.systemDefault(speed: current.systemSpeechSpeed)
    }

    func selectActiveTtsProfile(id: String) {
        var updated = voiceSettings
        if id == TtsEngineProfile.systemProfileId || updated.profiles.contains(where: { $0.id == id }) {
            updated.activeTtsProfileId = id
            voiceSettings = updated
        }
    }

    func setSystemSpeechSpeed(_ speed: Double) {
        var updated = voiceSettings
        updated.systemSpeechSpeed = min(max(speed, 0.5), 2.0)
        voiceSettings = updated
    }

    func setTtsProfileSpeed(id: String, speed: Double) {
        guard speed.isFinite, let index = voiceSettings.profiles.firstIndex(where: { $0.id == id }) else { return }
        let clamped = min(max(speed, 0.5), 2.0)
        guard voiceSettings.profiles[index].speed != clamped else { return }
        voiceSettings.profiles[index].speed = clamped
    }

    /// Saves or updates a cloud TTS profile. Any non-empty `apiKey` is persisted solely
    /// in the Keychain side-table (`IOSCredentialSideTable`), never in UserDefaults.
    @discardableResult
    func upsertTtsProfile(_ profile: TtsEngineProfile, apiKey: String?, activate: Bool = false) -> TtsEngineProfile? {
        var updated = profile
        let keyRef = IOSCredentialSideTable.ttsApiKey(profileId: updated.id)
        if updated.linkedChatProviderId != nil {
            guard updated.provider == .openaiCompatible, resolvedTtsApiKey(for: updated) != nil else { return nil }
        } else if let rawKey = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines), !rawKey.isEmpty {
            guard !DesktopHistoryRedaction.isPlaceholderCredential(rawKey),
                  voiceSecrets.store(key: keyRef, value: rawKey) else { return nil }
            updated.apiKeyRef = keyRef
        } else if let saved = voiceSettings.profiles.first(where: { $0.id == updated.id }) {
            guard saved.matchesManualService(provider: updated.provider, baseUrl: updated.baseUrl) else { return nil }
            updated.apiKeyRef = saved.apiKeyRef
        } else {
            updated.apiKeyRef = nil
        }

        var settings = voiceSettings
        if let idx = settings.profiles.firstIndex(where: { $0.id == updated.id }) {
            settings.profiles[idx] = updated
        } else {
            settings.profiles.append(updated)
        }
        if activate {
            settings.activeTtsProfileId = updated.id
        }
        voiceSettings = settings
        return updated
    }

    @discardableResult
    func deleteTtsProfile(id: String) -> Bool {
        var settings = voiceSettings
        guard let idx = settings.profiles.firstIndex(where: { $0.id == id }) else { return true }
        let removed = settings.profiles[idx]
        let keyRef = removed.apiKeyRef ?? IOSCredentialSideTable.ttsApiKey(profileId: removed.id)
        if removed.apiKeyRef != nil || voiceSecrets.load(key: keyRef) != nil {
            guard voiceSecrets.delete(key: keyRef) else { return false }
        }
        settings.profiles.remove(at: idx)
        if settings.activeTtsProfileId == id {
            settings.activeTtsProfileId = TtsEngineProfile.systemProfileId
        }
        voiceSettings = settings
        return true
    }

    func hasStoredTtsApiKey(for profile: TtsEngineProfile) -> Bool {
        guard let key = resolvedTtsApiKey(for: profile) else { return false }
        return !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func resolvedTtsApiKey(for profile: TtsEngineProfile) -> String? {
        if let linkedId = profile.linkedChatProviderId {
            guard profile.provider == .openaiCompatible,
                  let openAI = openAICompatibleChatProvider(byId: linkedId),
                  CloudTTSClient.httpEndpoint(baseUrl: openAI.baseURL, appending: "/audio/speech") != nil,
                  let key = try? apiKey(for: openAI.id) else { return nil }
            let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty || DesktopHistoryRedaction.isPlaceholderCredential(trimmed) ? nil : trimmed
        }
        guard let saved = voiceSettings.profiles.first(where: { $0.id == profile.id }),
              saved.matchesManualService(provider: profile.provider, baseUrl: profile.baseUrl),
              let keyRef = saved.apiKeyRef else { return nil }
        let loaded = voiceSecrets.load(key: keyRef)?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let loaded, !loaded.isEmpty, !DesktopHistoryRedaction.isPlaceholderCredential(loaded) {
            return loaded
        }
        return nil
    }

    func resolvedTtsBaseUrl(for profile: TtsEngineProfile) -> String {
        if let linkedId = profile.linkedChatProviderId, profile.provider == .openaiCompatible,
           let openAI = openAICompatibleChatProvider(byId: linkedId) {
            return openAI.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let explicit = profile.baseUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        if !explicit.isEmpty {
            return explicit
        }
        return profile.provider.defaultBaseUrl
    }

    @discardableResult
    func setCloudAsrApiKey(_ apiKey: String?) -> Bool {
        let trimmed = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let keyRef = IOSCredentialSideTable.voiceAsrApiKey()
        guard !trimmed.isEmpty, !DesktopHistoryRedaction.isPlaceholderCredential(trimmed),
              voiceSecrets.store(key: keyRef, value: trimmed) else { return false }
        voiceSettings.cloudAsrApiKeyRef = keyRef
        return true
    }

    func clearCloudAsrApiKey() -> Bool {
        guard voiceSecrets.delete(key: IOSCredentialSideTable.voiceAsrApiKey()) else { return false }
        voiceSettings.cloudAsrApiKeyRef = nil
        return true
    }

    func resolvedCloudAsrConfiguration(allowChatProviderFallback: Bool = true) -> (baseUrl: String, apiKey: String?, model: String) {
        let settings = voiceSettings
        let model = settings.cloudAsrModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "whisper-1"
            : settings.cloudAsrModel.trimmingCharacters(in: .whitespacesAndNewlines)

        if let linkedId = settings.cloudAsrLinkedProviderId, !linkedId.isEmpty {
            guard let openAI = openAICompatibleChatProvider(byId: linkedId) else { return ("", nil, model) }
            let key = (try? apiKey(for: openAI.id))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let validKey = key.isEmpty || DesktopHistoryRedaction.isPlaceholderCredential(key) ? nil : key
            return (openAI.baseURL, validKey, model)
        }

        if let keyRef = settings.cloudAsrApiKeyRef,
           let key = voiceSecrets.load(key: keyRef)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !key.isEmpty {
            let url = settings.cloudAsrBaseUrl.trimmingCharacters(in: .whitespacesAndNewlines)
            return (url.isEmpty ? "https://api.openai.com/v1" : url, key, model)
        }

        let url = settings.cloudAsrBaseUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        if allowChatProviderFallback, url.isEmpty, let fallback = firstOpenAICompatibleChatProviderWithKey() {
            return (fallback.baseURL, fallback.apiKey, model)
        }

        return (url.isEmpty ? "https://api.openai.com/v1" : url, nil, model)
    }

    func availableOpenAICompatibleChatProviders() -> [DesktopOpenAICompatibleProviderSummary] {
        providers.compactMap { provider in
            guard (provider.kind == .openAI || provider.kind == .responses),
                  provider.authMode == .apiKey || provider.authMode.isPlan else { return nil }
            let key = (try? apiKey(for: provider.id))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let name = provider.name.trimmingCharacters(in: .whitespacesAndNewlines)
            return DesktopOpenAICompatibleProviderSummary(
                id: provider.id.uuidString.lowercased(),
                name: name.isEmpty ? "OpenAI" : name,
                baseUrl: provider.baseURL,
                hasApiKey: !key.isEmpty && !DesktopHistoryRedaction.isPlaceholderCredential(key)
            )
        }
    }

    func signedInCodexVoiceAccount() -> DesktopCodexVoiceAccountSummary? {
        let codexProviders = providers.filter { $0.authMode == .codexOAuth }
        let ordered = codexProviders.sorted { lhs, rhs in
            if lhs.id == selectedProviderID { return true }
            if rhs.id == selectedProviderID { return false }
            return lhs.models.contains(where: \.enabled) && !rhs.models.contains(where: \.enabled)
        }
        for provider in ordered {
            let key = provider.id.uuidString.lowercased()
            if let tokens = loadCodexTokens(key) {
                let name = provider.name.trimmingCharacters(in: .whitespacesAndNewlines)
                return DesktopCodexVoiceAccountSummary(
                    providerId: key,
                    providerName: name.isEmpty ? "ChatGPT / Codex" : name,
                    email: tokens.email,
                    planType: tokens.planType,
                    accountId: tokens.accountId
                )
            }
        }
        if let tokens = loadCodexTokens(DesktopCodexVoiceAuthSlot.providerId) {
            return DesktopCodexVoiceAccountSummary(
                providerId: DesktopCodexVoiceAuthSlot.providerId,
                providerName: "ChatGPT 语音通道",
                email: tokens.email,
                planType: tokens.planType,
                accountId: tokens.accountId
            )
        }
        return nil
    }

    func signedInChatGptSiwcEmail() -> String? {
        let siwcProviders = providers.filter { $0.authMode == .chatgptSiwc }
        let ordered = siwcProviders.sorted { lhs, rhs in
            if lhs.id == selectedProviderID { return true }
            if rhs.id == selectedProviderID { return false }
            return lhs.models.contains(where: \.enabled) && !rhs.models.contains(where: \.enabled)
        }
        for provider in ordered {
            let key = provider.id.uuidString.lowercased()
            guard let credentials = loadSIWCCredentials(key) else { continue }
            for candidate in [credentials.email, credentials.name, provider.name] {
                if let trimmed = candidate?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty {
                    return trimmed
                }
            }
            return "ChatGPT"
        }
        return nil
    }

    var geminiLiveCustomVoice: String {
        _ = voiceCredentialRevision
        return voiceSecrets.load(key: IOSCredentialSideTable.geminiLiveCustomVoice) ?? ""
    }

    func saveGeminiLiveCustomVoice(_ input: String) throws {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let slot = IOSCredentialSideTable.geminiLiveCustomVoice
        guard !DesktopHistoryRedaction.isPlaceholderCredential(value) || value.isEmpty,
              value.isEmpty ? voiceSecrets.delete(key: slot) : voiceSecrets.store(key: slot, value: value) else {
            throw DesktopRuntimeError.message("复刻音色保存失败")
        }
        voiceCredentialRevision &+= 1
    }

    /// Returns the address to display after the Keychain write succeeds.
    func saveRealtimeKey(_ key: String, baseUrl: String, dashScope: Bool) throws -> String {
        let input = key.trimmingCharacters(in: .whitespacesAndNewlines)
        if dashScope {
            try saveDashScopeRealtime(apiKey: input, baseUrl: baseUrl)
            return input.isEmpty ? DashScopeRealtimeWire.defaultBase : baseUrl
        }
        if input.isEmpty {
            try clearGeminiLiveConfiguration()
            return GeminiLiveWireProtocol.defaultApiKeyBaseUrl
        }
        try saveGeminiLiveConfiguration(apiKey: input, baseUrl: baseUrl)
        return baseUrl
    }

    func saveDashScopeRealtime(apiKey: String, baseUrl: String = DashScopeRealtimeWire.defaultBase) throws {
        let input = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let slot = IOSCredentialSideTable.dashScopeRealtimeCredentials
        if input.isEmpty {
            guard voiceSecrets.delete(key: slot) else { throw DesktopRuntimeError.message("百炼密钥清除失败") }
        } else {
            guard !DesktopHistoryRedaction.isPlaceholderCredential(input),
                  let url = DashScopeRealtimeWire.socketURL(base: baseUrl, model: DashScopeVoiceOptions.defaultModel),
                  var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
                throw DesktopRuntimeError.message("请检查百炼地址和 API Key")
            }
            parts.path = ""
            parts.query = nil
            guard let base = parts.string else { throw DesktopRuntimeError.message("请检查百炼地址") }
            let data = try JSONEncoder().encode(DesktopRealtimeCredentials(apiKey: input, baseUrl: base))
            guard voiceSecrets.store(key: slot, value: String(decoding: data, as: UTF8.self)) else {
                throw DesktopRuntimeError.message("百炼密钥保存失败")
            }
        }
        voiceCredentialRevision &+= 1
    }

    // Inherit only an official workspace host. Decision relays never supply voice settings.
    func decisionWorkspaceHost() -> String? {
        if let host = DashScopeRealtimeWire.workspaceHost(voiceSettings.dashScopeVoice) { return host }
        func workspace(_ address: String) -> String? {
            guard DashScopeRealtimeWire.officialBase(address), let host = URL(string: address)?.host?.lowercased(),
                  host.hasSuffix(".maas.aliyuncs.com"), host.split(separator: ".").count == 5 else { return nil }
            return host
        }
        _ = voiceCredentialRevision
        if let raw = voiceSecrets.load(key: IOSCredentialSideTable.dashScopeRealtimeCredentials),
           let saved = try? JSONDecoder().decode(DesktopRealtimeCredentials.self, from: Data(raw.utf8)),
           let host = workspace(saved.baseUrl) { return host }
        return providers.lazy.compactMap { workspace($0.baseURL) }.first
    }

    func resolvedDashScopeRealtime() -> DesktopGeminiLiveConfiguration? {
        _ = voiceCredentialRevision
        func usableKey(_ raw: String?) -> String? {
            guard let key = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !key.isEmpty, !DesktopHistoryRedaction.isPlaceholderCredential(key) else { return nil }
            return key
        }
        let slot = IOSCredentialSideTable.dashScopeRealtimeCredentials
        if let raw = voiceSecrets.load(key: slot),
           let saved = try? JSONDecoder().decode(DesktopRealtimeCredentials.self, from: Data(raw.utf8)),
           let key = usableKey(saved.apiKey) {
            return .init(providerId: slot, providerName: "百炼", apiKey: key, baseUrl: saved.baseUrl)
        }
        for provider in providers where provider.kind == .openAI && provider.authMode == .apiKey
            && DashScopeRealtimeWire.officialBase(provider.baseURL) {
            if let key = usableKey(try? apiKey(for: provider.id)) {
                return .init(providerId: provider.id.uuidString, providerName: provider.name, apiKey: key, baseUrl: provider.baseURL)
            }
        }
        for profile in voiceSettings.profiles where profile.provider == .cosyvoice {
            let base = resolvedTtsBaseUrl(for: profile)
            if DashScopeRealtimeWire.officialBase(base), let key = usableKey(resolvedTtsApiKey(for: profile)) {
                return .init(providerId: profile.id, providerName: "CosyVoice", apiKey: key, baseUrl: base)
            }
        }
        return nil
    }

    func saveGeminiLiveConfiguration(apiKey: String, baseUrl: String = GeminiLiveWireProtocol.defaultApiKeyBaseUrl) throws {
        let input = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedBase = baseUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        let endpoint = trimmedBase.isEmpty ? GeminiLiveWireProtocol.defaultApiKeyBaseUrl : trimmedBase
        guard GeminiLiveWireProtocol.webSocketURL(baseUrl: endpoint, apiKey: "") != nil else {
            throw GeminiLiveError.invalidEndpoint
        }
        let existing = resolvedGeminiLiveConfiguration()
        let key = input.isEmpty && endpoint == existing?.baseUrl ? (existing?.apiKey ?? "") : input
        guard !key.isEmpty, !DesktopHistoryRedaction.isPlaceholderCredential(key) else {
            throw GeminiLiveError.missingConfiguration
        }
        let data = try JSONEncoder().encode(DesktopRealtimeCredentials(apiKey: key, baseUrl: endpoint))
        guard voiceSecrets.store(
            key: IOSCredentialSideTable.geminiLiveCredentials,
            value: String(decoding: data, as: UTF8.self)
        ) else {
            throw GeminiLiveError.credentialSaveFailed
        }
        voiceCredentialRevision &+= 1
    }

    func clearGeminiLiveConfiguration() throws {
        guard voiceSecrets.delete(key: IOSCredentialSideTable.geminiLiveCredentials) else {
            throw DesktopRuntimeError.message("无法清除 Gemini 专用密钥，请稍后重试。")
        }
        voiceCredentialRevision &+= 1
    }

    /// Resolves the Gemini API Key & Base URL for Gemini Live / Gemini Transcribe Live 1.
    /// Priority: dedicated voice Keychain slot -> configured Google Gemini API-key chat provider.
    func resolvedGeminiLiveConfiguration() -> DesktopGeminiLiveConfiguration? {
        let _ = voiceCredentialRevision
        if let raw = voiceSecrets.load(key: IOSCredentialSideTable.geminiLiveCredentials),
           let credentials = try? JSONDecoder().decode(DesktopRealtimeCredentials.self, from: Data(raw.utf8)) {
            let trimmedKey = credentials.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedKey.isEmpty, !DesktopHistoryRedaction.isPlaceholderCredential(trimmedKey) {
                let rawBase = credentials.baseUrl.trimmingCharacters(in: .whitespacesAndNewlines)
                let baseUrl = rawBase.isEmpty ? GeminiLiveWireProtocol.defaultApiKeyBaseUrl : rawBase
                return DesktopGeminiLiveConfiguration(
                    providerId: IOSCredentialSideTable.geminiLiveCredentials,
                    providerName: "Gemini Live",
                    apiKey: trimmedKey,
                    baseUrl: baseUrl
                )
            }
        }

        let geminiProviders = providers.filter { $0.kind == .gemini && $0.authMode == .apiKey }
        let ordered = geminiProviders.sorted { lhs, rhs in
            if lhs.id == selectedProviderID { return true }
            if rhs.id == selectedProviderID { return false }
            return lhs.models.contains(where: \.enabled) && !rhs.models.contains(where: \.enabled)
        }
        for provider in ordered {
            let rawKey = (try? apiKey(for: provider.id))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !rawKey.isEmpty, !DesktopHistoryRedaction.isPlaceholderCredential(rawKey) else { continue }
            let rawBase = provider.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
            let baseUrl = rawBase.isEmpty ? GeminiLiveWireProtocol.defaultApiKeyBaseUrl : rawBase
            let name = provider.name.trimmingCharacters(in: .whitespacesAndNewlines)
            return DesktopGeminiLiveConfiguration(
                providerId: provider.id.uuidString.lowercased(),
                providerName: name.isEmpty ? "Google Gemini" : name,
                apiKey: rawKey,
                baseUrl: baseUrl
            )
        }
        return nil
    }

    private func openAICompatibleChatProvider(byId id: String) -> DesktopProviderConfiguration? {
        providers.first {
            ($0.kind == .openAI || $0.kind == .responses)
                && ($0.authMode == .apiKey || $0.authMode.isPlan)
                && $0.id.uuidString.caseInsensitiveCompare(id) == .orderedSame
        }
    }

    private func firstOpenAICompatibleChatProviderWithKey() -> (baseURL: String, apiKey: String)? {
        for provider in providers where (provider.kind == .openAI || provider.kind == .responses)
            && (provider.authMode == .apiKey || provider.authMode.isPlan) {
            let key = (try? apiKey(for: provider.id))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !key.isEmpty && !DesktopHistoryRedaction.isPlaceholderCredential(key) {
                return (provider.baseURL, key)
            }
        }
        return nil
    }
}
