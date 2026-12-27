import XCTest
@preconcurrency import Shared
@testable import iosApp

@MainActor
final class IOSVoiceTTSTests: XCTestCase {

    // MARK: - SpeechTextNormalizer

    func testNormalizerStripsSplitMarkersMarkdownCodeBlocksTablesUrlsAndEmoji() {
        let raw = """
        ### 结论摘要 🚀

        **重点在这里**<amber-split/>查看 [官方文档](https://example.com/docs/very-long-path-that-should-not-be-read) 或 `config.json`。

        ```swift
        let secret = 42
        print(secret)
        ```

        | 名称 | 数值 |
        | --- | --- |
        | A | 100 |

        详情见 https://example.com/some/very/long/url/with/query?a=1&b=2 🎉
        """

        let cleaned = SpeechTextNormalizer.normalizeForSpeech(raw)

        XCTAssertFalse(cleaned.contains("<amber-split/>"))
        XCTAssertFalse(cleaned.contains("###"))
        XCTAssertFalse(cleaned.contains("**"))
        XCTAssertFalse(cleaned.contains("`"))
        XCTAssertFalse(cleaned.contains("let secret = 42"))
        XCTAssertFalse(cleaned.contains("| --- |"))
        XCTAssertFalse(cleaned.contains("🚀"))
        XCTAssertFalse(cleaned.contains("🎉"))
        XCTAssertTrue(cleaned.contains("结论摘要"))
        XCTAssertTrue(cleaned.contains("重点在这里"))
        XCTAssertTrue(cleaned.contains("官方文档"))
        XCTAssertTrue(cleaned.contains(SpeechTextNormalizer.codeBlockSpokenCue))
        XCTAssertTrue(cleaned.contains(SpeechTextNormalizer.tableSpokenCue))
        XCTAssertTrue(cleaned.contains(SpeechTextNormalizer.linkSpokenCue))
    }

    // MARK: - StreamingSentenceChunker

    func testChunkerFirstSentenceFastStartOnSentenceEnd() {
        var chunker = StreamingSentenceChunker()
        XCTAssertEqual(chunker.append("好的。"), []) // < 6 chars, keep buffering
        let first = chunker.append("我马上帮你查一下。")
        XCTAssertEqual(first, ["好的。我马上帮你查一下。"])
    }

    func testChunkerFirstSentenceCutsOnClauseWhenExceeding18Chars() {
        var chunker = StreamingSentenceChunker()
        let emitted = chunker.append("我已经帮你把今天下午的日程全部核对了一遍，接下来告诉你最重要的三件事")
        XCTAssertEqual(emitted.count, 1)
        XCTAssertTrue(emitted[0].hasSuffix("，"))
        XCTAssertGreaterThanOrEqual(emitted[0].count, 6)

        let drained = chunker.finish()
        XCTAssertEqual(drained, ["接下来告诉你最重要的三件事"])
    }

    func testChunkerSubsequentChunksTargetNaturalSentenceLengthAndDrainRemainder() {
        var chunker = StreamingSentenceChunker()
        let first = chunker.append("先说核心结论，这次方案很稳妥。")
        XCTAssertEqual(first, ["先说核心结论，这次方案很稳妥。"])

        // Short 6-char sentence after first chunk waits to merge for smoother prosody (< 20 chars).
        XCTAssertEqual(chunker.append("第一步很简单。"), [])
        let second = chunker.append("我们直接复用系统原生回声消除和语音识别接口。")
        XCTAssertEqual(second, ["第一步很简单。我们直接复用系统原生回声消除和语音识别接口。"])

        let tail = chunker.finish()
        XCTAssertTrue(tail.isEmpty)
    }

    func testChunkerHandlesStreamingFencedCodeBlockWithoutSpeakingCode() {
        var chunker = StreamingSentenceChunker()
        let pre = chunker.append("先看下这段示例：\n```swift\nlet a = 1\n")
        XCTAssertTrue(pre.contains(SpeechTextNormalizer.codeBlockSpokenCue))
        XCTAssertFalse(pre.joined().contains("let a = 1"))

        let closed = chunker.append("let b = 2\n```\n执行完就能看到结果了。")
        let all = closed + chunker.finish()
        XCTAssertFalse(all.joined().contains("let b = 2"))
        XCTAssertTrue(all.joined().contains("执行完就能看到结果了。"))
    }

    // MARK: - Secure Credential Storage (No Plaintext Key in UserDefaults)

    func testTtsProfileStoresApiKeyInCredentialSideTableOnlyAndNeverInUserDefaults() throws {
        let suite = "VoiceTTSCreds-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        var keychainMemory: [String: String] = [:]
        let store = IOSSharedSettingsStore(
            userDefaults: defaults,
            loadCredential: { keychainMemory[$0] },
            storeCredential: { key, value in
                keychainMemory[key] = value
                return true
            },
            deleteCredential: { key in
                keychainMemory.removeValue(forKey: key)
                return true
            }
        )

        let secretKey = "sk-tts-super-secret-\(UUID().uuidString)"
        let profile = TtsEngineProfile(
            id: "profile-minimax-1",
            name: "MiniMax 女声",
            provider: .minimax,
            baseUrl: TtsProviderKind.minimax.defaultBaseUrl,
            apiKeyRef: nil,
            linkedChatProviderId: nil,
            groupId: "group-123",
            model: "speech-2.6-turbo",
            voiceId: "female-shaonv",
            speed: 1.05,
            instructions: "",
            streaming: true
        )

        let saved = try XCTUnwrap(store.upsertTtsProfile(profile, apiKey: secretKey, activate: true))
        XCTAssertEqual(store.activeTtsProfile().id, saved.id)
        XCTAssertEqual(store.resolvedTtsApiKey(for: saved), secretKey)

        // Verify UserDefaults raw persisted JSON never contains the secret key.
        let persistedData = try XCTUnwrap(defaults.data(forKey: IOSSharedSettingsStore.voiceSettingsDefaultsKey))
        let persistedString = String(decoding: persistedData, as: UTF8.self)
        XCTAssertFalse(persistedString.contains(secretKey), "Raw TTS API key must never be persisted to UserDefaults")
        XCTAssertEqual(keychainMemory[IOSCredentialSideTable.ttsApiKey(profileId: saved.id)], secretKey)

        var edited = saved
        edited.name = "我的朗读声音"
        edited.voiceId = ""
        let updated = try XCTUnwrap(store.upsertTtsProfile(edited, apiKey: nil))
        XCTAssertEqual(store.activeTtsProfile().name, edited.name)
        XCTAssertEqual(store.activeTtsProfile().voiceId, "")
        XCTAssertEqual(store.resolvedTtsApiKey(for: updated), secretKey)

        // Deleting profile cleans Keychain ref and falls back active profile to system.
        store.deleteTtsProfile(id: saved.id)
        XCTAssertNil(keychainMemory[IOSCredentialSideTable.ttsApiKey(profileId: saved.id)])
        XCTAssertEqual(store.activeTtsProfile().provider, .system)
    }

    func testTtsProfileCanReuseExistingOpenAIChatProviderCredentials() throws {
        let suite = "VoiceTTSReuse-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        var keychainMemory: [String: String] = [:]
        let store = IOSSharedSettingsStore(
            userDefaults: defaults,
            loadCredential: { keychainMemory[$0] },
            storeCredential: { k, v in keychainMemory[k] = v; return true },
            deleteCredential: { k in keychainMemory.removeValue(forKey: k); return true }
        )

        let provider = IosSettingsMutations.shared.buildOpenAIProvider(
            name: "My OpenAI",
            apiKey: "sk-reused-chat-key",
            baseUrl: "https://proxy.example.com/v1",
            modelName: "GPT",
            modelId: "gpt-4o"
        )
        store.addProvider(provider)
        let providerId = provider.id.description()

        let linkedProfile = TtsEngineProfile(
            id: "openai-linked",
            name: "复用 OpenAI TTS",
            provider: .openaiCompatible,
            baseUrl: "https://unrelated.example.com/v1",
            apiKeyRef: nil,
            linkedChatProviderId: providerId,
            groupId: nil,
            model: "gpt-4o-mini-tts",
            voiceId: "coral",
            speed: 1.0,
            instructions: "温暖自然",
            streaming: true
        )
        let saved = try XCTUnwrap(store.upsertTtsProfile(linkedProfile, apiKey: nil, activate: true))
        XCTAssertEqual(store.resolvedTtsApiKey(for: saved), "sk-reused-chat-key")
        XCTAssertEqual(store.resolvedTtsBaseUrl(for: saved), "https://proxy.example.com/v1")

        var settings = store.voiceSettings
        settings.cloudAsrBaseUrl = linkedProfile.baseUrl
        store.voiceSettings = settings
        XCTAssertNil(store.resolvedCloudAsrConfiguration().apiKey)
        settings.cloudAsrLinkedProviderId = providerId
        store.voiceSettings = settings
        XCTAssertEqual(store.resolvedCloudAsrConfiguration().baseUrl, "https://proxy.example.com/v1")
        XCTAssertEqual(store.resolvedCloudAsrConfiguration().apiKey, "sk-reused-chat-key")
    }

    func testVoiceAPIEndpointsPreserveQueryAndUseOfficialRoot() {
        XCTAssertEqual(
            CloudTTSClient.buildOpenAISpeechEndpoint(baseUrl: "https://api.openai.com/?region=cn")?.absoluteString,
            "https://api.openai.com/v1/audio/speech?region=cn"
        )
        XCTAssertEqual(
            CloudWhisperASRService.buildTranscriptionEndpoint(baseUrl: "https://proxy.example.com/api/audio/transcriptions?version=2")?.absoluteString,
            "https://proxy.example.com/api/audio/transcriptions?version=2"
        )
        XCTAssertNil(CloudTTSClient.buildOpenAISpeechEndpoint(baseUrl: "proxy.example.com/v1"))
        XCTAssertEqual(
            CloudTTSClient.buildDashScopeSpeechEndpoint(baseUrl: "https://workspace.cn-beijing.maas.aliyuncs.com/compatible-mode/v1")?.path,
            "/api/v1/services/audio/tts/SpeechSynthesizer"
        )
        XCTAssertNil(CloudTTSClient.buildDashScopeSpeechEndpoint(baseUrl: "https://api.siliconflow.cn/v1"))
    }

    func testProviderCancellationErrorDrainsActiveQueueThroughFallback() async {
        let player = StreamingAudioPlayer(synthesizer: CancellingCloudTTSSynthesizer(), backend: MockStreamingAudioBackend())
        let done = XCTestExpectation(description: "Playback queue drained")
        var fallbackText: [String] = []
        var started: [String] = []
        player.onSentenceStarted = { started.append("\($0):\($1)") }
        player.onFallbackToSystem = { text, _, finished in
            XCTAssertEqual(started.count, fallbackText.count)
            player.systemFallbackDidStart()
            fallbackText.append(text)
            finished()
        }
        player.onDidFinishAll = { done.fulfill() }
        let profile = TtsEngineProfile.systemDefault(speed: 1)
        player.startSession(config: .init(profile: profile, apiKey: "test", baseUrl: ""))
        player.enqueue(sentence: "第一句")
        player.enqueue(sentence: "第二句")
        player.markStreamFinished()
        await fulfillment(of: [done], timeout: 2)
        XCTAssertEqual(fallbackText, ["第一句", "第二句"])
        XCTAssertEqual(started, ["0:第一句", "1:第二句"])
        XCTAssertFalse(player.isPlayingOrPending)
    }

    // MARK: - Cloud TTS Protocol & Fallback to System TTS

    func testMiniMaxHexResponseDecodingAndEndpointBuilder() throws {
        let endpoint = CloudTTSClient.buildMiniMaxEndpoint(
            baseUrl: "https://api.minimaxi.com/v1/",
            groupId: "998877"
        )
        XCTAssertEqual(endpoint?.absoluteString, "https://api.minimaxi.com/v1/t2a_v2?GroupId=998877")

        let payload = """
        {"base_resp":{"status_code":0,"status_msg":"success"},"data":{"audio":"4944330300"}}
        """
        let decoded = try CloudTTSClient.decodeMiniMaxT2AResponse(Data(payload.utf8))
        XCTAssertEqual(decoded, Data([0x49, 0x44, 0x33, 0x03, 0x00]))
    }

    func testPauseRetainsPrefetchAndResumesWithoutReplaying() async throws {
        let backend = MockStreamingAudioBackend()
        let player = StreamingAudioPlayer(synthesizer: MockCloudTTSSynthesizer(delayNanoseconds: 1_000_000),
                                          backend: backend)
        var level: Float = 0
        var finished = false
        player.onOutputLevelChanged = { level = $0 }
        player.onDidFinishAll = { finished = true }
        player.startSession(config: .init(profile: .systemDefault(speed: 1), apiKey: nil, baseUrl: ""))
        player.enqueue(sentence: "甲")
        player.enqueue(sentence: "乙")
        player.markStreamFinished()
        player.pause()
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertTrue(backend.playedPayloads.isEmpty)
        XCTAssertTrue(player.resume())
        for _ in 0..<50 where backend.playedPayloads.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertGreaterThan(level, 0)
        player.pause()
        XCTAssertTrue(backend.isPaused)
        XCTAssertEqual(level, 0)
        player.playbackRate = 1.75
        XCTAssertEqual(backend.playbackRate, 1.75)
        XCTAssertTrue(player.resume())
        XCTAssertFalse(backend.isPaused)
        XCTAssertEqual(backend.playedPayloads.count, 1)
        backend.finishCurrentChunk()
        for _ in 0..<50 where backend.playedPayloads.count < 2 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(backend.playedPayloads.map { String(decoding: $0, as: UTF8.self) }, ["audio:甲", "audio:乙"])
        player.pause()
        backend.finishCurrentChunk()
        XCTAssertFalse(finished)
        XCTAssertTrue(player.resume())
        XCTAssertTrue(finished)
    }

    func testManagedCloudSpeechResumesPrefetchAfterSessionActivation() async throws {
        let backend = MockStreamingAudioBackend()
        let player = IOSTTSPlayer(cloudSynthesizer: MockCloudTTSSynthesizer(), playbackBackend: backend)
        defer { player.stop() }
        let profile = TtsEngineProfile(id: "cloud", name: "Cloud", provider: .openaiCompatible,
            baseUrl: "https://example.test/v1", apiKeyRef: nil, linkedChatProviderId: nil, groupId: nil,
            model: "tts", voiceId: "coral", speed: 1, instructions: "", streaming: true)
        var finished = false
        player.speak(text: "完整播报测试。", profile: profile, apiKey: "test-only", baseUrl: profile.baseUrl,
                     onFinishedAll: { finished = true })
        XCTAssertTrue(backend.playedPayloads.isEmpty)
        for _ in 0..<150 where backend.playedPayloads.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(backend.playedPayloads.count, 1)
        XCTAssertFalse(finished)
        backend.finishCurrentChunk()
        XCTAssertTrue(finished)
        XCTAssertFalse(player.isSpeaking)
    }

    func testCloudTTSPrefetchOrderingAndInterruptFadeOut() async {
        let synthesizer = MockCloudTTSSynthesizer(delayNanoseconds: 5_000_000)
        let backend = MockStreamingAudioBackend()
        let player = StreamingAudioPlayer(synthesizer: synthesizer, backend: backend, maxPrefetch: 2)

        let profile = TtsEngineProfile(
            id: "cloud-1",
            name: "Cloud",
            provider: .openaiCompatible,
            baseUrl: "https://api.openai.com/v1",
            apiKeyRef: nil,
            linkedChatProviderId: nil,
            groupId: nil,
            model: "gpt-4o-mini-tts",
            voiceId: "coral",
            speed: 1.0,
            instructions: "",
            streaming: true
        )

        var finishedAll = false
        player.onDidFinishAll = { finishedAll = true }
        player.startSession(config: .init(profile: profile, apiKey: "sk-test", baseUrl: profile.baseUrl))
        player.enqueue(sentence: "第一句测试文本。")
        player.enqueue(sentence: "第二句测试文本。")
        player.enqueue(sentence: "第三句测试文本。")
        player.markStreamFinished()

        try? await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(backend.playedPayloads.count, 1)
        XCTAssertEqual(String(decoding: backend.playedPayloads[0], as: UTF8.self), "audio:第一句测试文本。")

        backend.finishCurrentChunk()
        try? await Task.sleep(for: .milliseconds(40))
        XCTAssertEqual(backend.playedPayloads.count, 2)
        XCTAssertEqual(String(decoding: backend.playedPayloads[1], as: UTF8.self), "audio:第二句测试文本。")

        backend.finishCurrentChunk()
        try? await Task.sleep(for: .milliseconds(40))
        XCTAssertEqual(backend.playedPayloads.count, 3)
        XCTAssertEqual(String(decoding: backend.playedPayloads[2], as: UTF8.self), "audio:第三句测试文本。")

        backend.finishCurrentChunk()
        XCTAssertTrue(finishedAll)

        // Verify interrupt fadeOutMs propagation.
        player.startSession(config: .init(profile: profile, apiKey: "sk-test", baseUrl: profile.baseUrl))
        player.enqueue(sentence: "被打断的句子。")
        try? await Task.sleep(for: .milliseconds(30))
        player.interrupt(fadeOutMs: 50)
        XCTAssertEqual(backend.lastInterruptFadeOutMs, 50)
        XCTAssertFalse(player.isPlayingOrPending)
    }

    func testCloudTTSFailureFallsBackGracefullyToSystemTTS() async {
        let failingSynth = FailingCloudTTSSynthesizer()
        let backend = MockStreamingAudioBackend()
        let player = IOSTTSPlayer(cloudSynthesizer: failingSynth, playbackBackend: backend)
        defer { player.stop() }

        let cloudProfile = TtsEngineProfile(
            id: "cloud-fail",
            name: "Cloud Fail",
            provider: .cosyvoice,
            baseUrl: "https://api.siliconflow.cn/v1",
            apiKeyRef: nil,
            linkedChatProviderId: nil,
            groupId: nil,
            model: "FunAudioLLM/CosyVoice2-0.5B",
            voiceId: "alex",
            speed: 1.0,
            instructions: "",
            streaming: true
        )

        player.speak(
            text: "这是一段会触发云端失败并自动降级到系统语音的测试文本。",
            profile: cloudProfile,
            apiKey: "sk-broken",
            baseUrl: cloudProfile.baseUrl,
            manageAudioKeepAlive: false
        )

        for _ in 0..<100 where player.fallbackNotice == nil {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNotNil(player.fallbackNotice)
        XCTAssertTrue(player.fallbackNotice?.contains("系统语音") == true)
        XCTAssertNotNil(player.lastError)
    }
}

// MARK: - Test Doubles

private struct CancellingCloudTTSSynthesizer: CloudTTSSynthesizing {
    func synthesize(text: String, profile: TtsEngineProfile, apiKey: String?, resolvedBaseUrl: String) async throws -> CloudTTSAudioChunk {
        throw CancellationError()
    }
}

private final class MockCloudTTSSynthesizer: CloudTTSSynthesizing, @unchecked Sendable {
    let delayNanoseconds: UInt64

    init(delayNanoseconds: UInt64 = 0) {
        self.delayNanoseconds = delayNanoseconds
    }

    func synthesize(
        text: String,
        profile: TtsEngineProfile,
        apiKey: String?,
        resolvedBaseUrl: String
    ) async throws -> CloudTTSAudioChunk {
        if delayNanoseconds > 0 {
            try await Task.sleep(nanoseconds: delayNanoseconds)
        }
        return CloudTTSAudioChunk(data: Data("audio:\(text)".utf8), formatHint: "mp3")
    }
}

private final class FailingCloudTTSSynthesizer: CloudTTSSynthesizing, @unchecked Sendable {
    func synthesize(
        text: String,
        profile: TtsEngineProfile,
        apiKey: String?,
        resolvedBaseUrl: String
    ) async throws -> CloudTTSAudioChunk {
        throw CloudTTSError.httpError(statusCode: 503, message: "Service Unavailable")
    }
}

@MainActor
private final class MockStreamingAudioBackend: StreamingAudioPlaybackBackend {
    var playbackRate: Float = 1
    var isPaused = false
    func pause() { isPaused = true }
    func resume() -> Bool { isPaused = false; return true }

    var onFinishedChunk: (() -> Void)?
    var onOutputLevelChanged: ((Float) -> Void)?
    var playedPayloads: [Data] = []
    var lastInterruptFadeOutMs: Int?

    func play(audioData: Data) throws {
        playedPayloads.append(audioData)
        onOutputLevelChanged?(0.65)
    }

    func finishCurrentChunk() {
        onOutputLevelChanged?(0)
        onFinishedChunk?()
    }

    func interrupt(fadeOutMs: Int) {
        lastInterruptFadeOutMs = fadeOutMs
        onOutputLevelChanged?(0)
    }

    func stopImmediately() {
        interrupt(fadeOutMs: 0)
    }
}
