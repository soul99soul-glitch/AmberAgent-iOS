import XCTest
@testable import AmberMac

@MainActor final class DesktopVoiceCredentialTests: XCTestCase {
    private struct ReadOnlySecrets: DesktopVoiceSecretStore {
        let values: DesktopMemoryVoiceSecretStore
        func load(key: String) -> String? { values.load(key: key) }
        func store(key: String, value: String) -> Bool { false }
        func delete(key: String) -> Bool { false }
    }

    func testWhisperRejectsEmptyPlaceholderAndFailedWritesWithoutLosingTheSavedKey() {
        let suite = "amber.whisper.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let secrets = DesktopMemoryVoiceSecretStore()
        let settings = DesktopSettings(defaults: defaults, credentials: DesktopMemoryCredentials(), voiceSecrets: secrets)
        settings.voiceSettings.cloudAsrBaseUrl = "https://voice.invalid/v1"
        XCTAssertTrue(settings.setCloudAsrApiKey("old"))
        XCTAssertFalse(settings.setCloudAsrApiKey(" \n "))
        XCTAssertFalse(settings.setCloudAsrApiKey(nil))
        XCTAssertFalse(settings.setCloudAsrApiKey("[REDACTED]"))
        XCTAssertEqual(settings.resolvedCloudAsrConfiguration().apiKey, "old")

        let locked = DesktopSettings(defaults: defaults, credentials: DesktopMemoryCredentials(),
            voiceSecrets: ReadOnlySecrets(values: secrets))
        XCTAssertFalse(locked.setCloudAsrApiKey("new"))
        XCTAssertFalse(locked.clearCloudAsrApiKey())
        XCTAssertEqual(locked.resolvedCloudAsrConfiguration().apiKey, "old")

        XCTAssertTrue(settings.clearCloudAsrApiKey())
        XCTAssertNil(secrets.load(key: IOSCredentialSideTable.voiceAsrApiKey()))
        XCTAssertNil(settings.voiceSettings.cloudAsrApiKeyRef)
        XCTAssertNil(settings.resolvedCloudAsrConfiguration().apiKey)
    }

    func testClearingRealtimeKeyResetsAddressAndTrimsLegacyDashScopeKeys() throws {
        let suite = "amber.clear.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let secrets = DesktopMemoryVoiceSecretStore()
        let settings = DesktopSettings(defaults: defaults, credentials: DesktopMemoryCredentials(), voiceSecrets: secrets)
        let old = "https://relay.test"
        secrets.store(key: IOSCredentialSideTable.dashScopeRealtimeCredentials,
                      value: #"{"baseUrl":"https://relay.test","apiKey":"  legacy-key\n"}"#)
        XCTAssertEqual(settings.resolvedDashScopeRealtime()?.apiKey, "legacy-key")
        try settings.saveGeminiLiveConfiguration(apiKey: "custom", baseUrl: old)
        for dash in [true, false] {
            let address = try settings.saveRealtimeKey("", baseUrl: old, dashScope: dash)
            XCTAssertEqual(address, dash ? DashScopeRealtimeWire.defaultBase : GeminiLiveWireProtocol.defaultApiKeyBaseUrl)
            _ = try settings.saveRealtimeKey("new", baseUrl: address, dashScope: dash)
            let saved = dash ? settings.resolvedDashScopeRealtime() : settings.resolvedGeminiLiveConfiguration()
            XCTAssertEqual(saved?.baseUrl, address)
        }
        try settings.saveDashScopeRealtime(apiKey: "")
        let provider = DesktopProviderConfiguration(name: "百炼", kind: .openAI,
            baseURL: "https://dashscope.aliyuncs.com/compatible-mode/v1", modelID: "qwen")
        try settings.saveProvider(provider, apiKey: "  chat-key\n")
        XCTAssertEqual(settings.resolvedDashScopeRealtime()?.apiKey, "chat-key")
    }

    func testLiveMigrationAndKeychainIsolation() throws {
        let suite = "amber.live.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let secrets = DesktopMemoryVoiceSecretStore()
        func open() -> DesktopSettings {
            DesktopSettings(defaults: defaults, credentials: DesktopMemoryCredentials(), voiceSecrets: secrets)
        }
        let old = #"{"callEngineMode":"gemini_live","geminiLiveModel":"gemini-3.8-live-extended-thinking","geminiLiveVoice":"Kore","systemSpeechSpeed":1.2}"#
        defaults.set(Data(old.utf8), forKey: DesktopSettings.voiceSettingsDefaultsKey)
        let settings = open()
        XCTAssertEqual(settings.voiceSettings.geminiLiveModel, .extendedThinking)
        XCTAssertEqual(settings.voiceSettings.geminiLiveVoice, .kore)
        XCTAssertEqual(settings.voiceSettings.systemSpeechSpeed, 1.2)
        let unknown = old.replacingOccurrences(of: "Kore", with: "unknown")
        let decoded = try JSONDecoder().decode(DesktopVoiceSettings.self, from: Data(unknown.utf8))
        XCTAssertEqual(decoded.geminiLiveVoice, .fola)
        XCTAssertEqual(decoded.callEngineMode, .geminiLive)
        XCTAssertEqual(decoded.systemSpeechSpeed, 1.2)
        try settings.saveGeminiLiveCustomVoice("voicekey_private")
        try settings.saveDashScopeRealtime(apiKey: "secret-fixture", baseUrl: "https://relay.test/v1?ignored=yes")
        XCTAssertThrowsError(try settings.saveDashScopeRealtime(apiKey: "[REDACTED]"))
        settings.voiceSettings.callEngineMode = .dashscopeRealtime
        let reopened = open()
        XCTAssertEqual(reopened.voiceSettings.callEngineMode, .dashscopeRealtime)
        XCTAssertEqual(reopened.resolvedDashScopeRealtime()?.baseUrl, "wss://relay.test")
        XCTAssertEqual(reopened.resolvedDashScopeRealtime()?.apiKey, "secret-fixture")
        XCTAssertEqual(reopened.geminiLiveCustomVoice, "voicekey_private")
        XCTAssertEqual(GeminiLiveModel.duplex.voiceName(.kore, custom: reopened.geminiLiveCustomVoice), "Fola")
        let saved = try XCTUnwrap(defaults.data(forKey: DesktopSettings.voiceSettingsDefaultsKey))
        XCTAssertNil(saved.range(of: Data("secret-fixture".utf8)))
        XCTAssertNil(saved.range(of: Data("voicekey_private".utf8)))
        try reopened.saveDashScopeRealtime(apiKey: "")
        XCTAssertNil(reopened.resolvedDashScopeRealtime())
        XCTAssertEqual(reopened.geminiLiveCustomVoice, "voicekey_private")
    }

    func testGeminiOverrideCanBeEditedAfterReopeningAndClearedToReuseLatestChatKey() throws {
        let suite = "amber.gemini.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let secrets = DesktopMemoryVoiceSecretStore(), chat = DesktopMemoryCredentials()
        let first = DesktopSettings(defaults: defaults, credentials: chat, voiceSecrets: secrets)
        try first.saveGeminiLiveConfiguration(apiKey: "voice-a")
        let settings = DesktopSettings(defaults: defaults, credentials: chat, voiceSecrets: secrets)
        XCTAssertEqual(settings.resolvedGeminiLiveConfiguration()?.apiKey, "voice-a")
        let provider = DesktopProviderConfiguration(name: "Gemini", kind: .gemini,
            baseURL: "https://chat.invalid/v1beta", modelID: "gemini")
        try settings.saveProvider(provider, apiKey: "chat")
        try settings.saveGeminiLiveConfiguration(apiKey: "voice-b")
        try settings.saveProvider(provider, apiKey: "chat-updated")
        XCTAssertEqual(settings.resolvedGeminiLiveConfiguration()?.apiKey, "voice-b")
        let locked = DesktopSettings(defaults: defaults, credentials: chat, voiceSecrets: ReadOnlySecrets(values: secrets))
        XCTAssertThrowsError(try locked.clearGeminiLiveConfiguration())
        XCTAssertEqual(locked.resolvedGeminiLiveConfiguration()?.apiKey, "voice-b")
        let revision = settings.voiceCredentialRevision
        try settings.clearGeminiLiveConfiguration()
        XCTAssertGreaterThan(settings.voiceCredentialRevision, revision)
        XCTAssertNil(secrets.load(key: IOSCredentialSideTable.geminiLiveCredentials))
        let fallback = try XCTUnwrap(settings.resolvedGeminiLiveConfiguration())
        XCTAssertEqual(fallback.apiKey, "chat-updated")
        XCTAssertEqual(fallback.baseUrl, provider.baseURL)
    }
}
