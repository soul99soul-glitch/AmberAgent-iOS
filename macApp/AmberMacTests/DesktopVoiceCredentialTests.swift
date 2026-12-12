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
