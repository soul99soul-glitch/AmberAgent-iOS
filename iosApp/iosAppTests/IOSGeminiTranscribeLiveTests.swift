import AVFoundation
import Foundation
import XCTest
@preconcurrency import Shared
@testable import iosApp

@MainActor
final class IOSGeminiTranscribeLiveTests: XCTestCase {
    override func tearDown() async throws {
        VoiceCallRuntimeRegistry.shared.resetForTesting()
        try await super.tearDown()
    }

    private func makeIsolatedSettingsStore() -> IOSSharedSettingsStore {
        let suite = "GeminiTranscribeLiveTest-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        var memory: [String: String] = [:]
        return IOSSharedSettingsStore(
            userDefaults: defaults,
            loadCredential: { memory[$0] },
            storeCredential: { k, v in memory[k] = v; return true },
            deleteCredential: { k in memory.removeValue(forKey: k); return true }
        )
    }

    private func makeFastTiming(
        setupTimeoutSeconds: TimeInterval = 0.2,
        mergeWindowSeconds: TimeInterval = 0.04,
        streamEndFallbackSeconds: TimeInterval = 0.08,
        maxSessionAgeSeconds: TimeInterval = 560.0,
        reconnectBackoffSeconds: [TimeInterval] = [0.01, 0.01, 0.01],
        silenceSeconds: TimeInterval = 0.05
    ) -> GeminiTranscribeLiveASRService.TimingConfig {
        GeminiTranscribeLiveASRService.TimingConfig(
            setupTimeoutSeconds: setupTimeoutSeconds,
            serverFinalMergeWindowSeconds: mergeWindowSeconds,
            audioStreamEndFallbackSeconds: streamEndFallbackSeconds,
            maxSessionAgeSeconds: maxSessionAgeSeconds,
            reconnectBackoffSeconds: reconnectBackoffSeconds,
            silenceDurationProvider: { _ in silenceSeconds }
        )
    }

    private func makeService(
        timing: GeminiTranscribeLiveASRService.TimingConfig,
        webSocketFactory: @escaping @MainActor () -> MockTranscribeWebSocket
    ) -> GeminiTranscribeLiveASRService {
        GeminiTranscribeLiveASRService(
            configurationProvider: {
                IOSGeminiLiveConfiguration(
                    providerId: IOSCredentialSideTable.geminiLiveCredentials,
                    providerName: "Gemini Live",
                    apiKey: "test-key",
                    baseUrl: GeminiLiveWireProtocol.defaultApiKeyBaseUrl
                )
            },
            webSocketFactory: webSocketFactory,
            timing: timing
        )
    }

    private func makePCMBuffer(
        commonFormat: AVAudioCommonFormat,
        sampleRate: Double,
        frameCount: Int,
        fillValue: Float = 0.5
    ) throws -> AVAudioPCMBuffer {
        let format = try XCTUnwrap(AVAudioFormat(
            commonFormat: commonFormat,
            sampleRate: sampleRate,
            channels: 1,
            interleaved: false
        ))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frameCount)))
        buffer.frameLength = AVAudioFrameCount(frameCount)
        switch commonFormat {
        case .pcmFormatFloat32:
            let ptr = try XCTUnwrap(buffer.floatChannelData?[0])
            for i in 0..<frameCount { ptr[i] = fillValue }
        case .pcmFormatInt16:
            let ptr = try XCTUnwrap(buffer.int16ChannelData?[0])
            let v = Int16(max(-32768, min(32767, Int((fillValue * 32767.0).rounded()))))
            for i in 0..<frameCount { ptr[i] = v }
        case .pcmFormatInt32:
            let ptr = try XCTUnwrap(buffer.int32ChannelData?[0])
            let v = Int32(max(Double(Int32.min), min(Double(Int32.max), Double(fillValue) * 2147483647.0)))
            for i in 0..<frameCount { ptr[i] = v }
        default:
            XCTFail("Unsupported test format")
        }
        return buffer
    }

    // MARK: - 1. Setup JSON, Wire Protocol & CustomVocabulary Sanitization

    func testSetupMessageStrictContractAndCustomVocabularySanitization() throws {
        // Custom vocabulary sanitization, deduplication & privacy blacklist
        let built = GeminiTranscribeCustomVocabularyBuilder.build(
            agentDisplayName: "赵匡胤",
            agentAliases: ["赵大哥", "amber", "a", String(repeating: "长", count: 41)],
            userNickname: "阿晴",
            extraTerms: [
                "sk-proj-secret123",
                "AIzaSyD-123456789",
                "ghp_secretToken",
                "gho_anotherToken",
                "xoxb-slack-token",
                "Bearer secret-jwt",
                "eyJhbGciOiJIUzI1NiJ9",
                "https://example.com",
                "http://internal.local",
                "custom://scheme",
                "user@example.com",
                "手机13812345678",
                "{\"json\":true}",
                "[array]",
                "/etc/passwd",
                "C:\\secret",
                "key=value",
                "line1\nline2",
                "  Synara   Hub  ",
                "synara hub"
            ]
        )
        XCTAssertEqual(built, ["Amber", "赵匡胤", "赵大哥", "阿晴", "Synara Hub"])

        // Protocol cap <= 1,000 and default cap <= 100
        let manyTerms = (0..<1_500).map { "Term\($0)" }
        XCTAssertEqual(GeminiTranscribeCustomVocabularyBuilder.sanitize(manyTerms).count, 100)
        XCTAssertEqual(GeminiTranscribeCustomVocabularyBuilder.sanitize(manyTerms, maxCount: 2_000).count, 1_000)

        // Setup message with custom vocabulary & no handle
        let setupRoot = GeminiTranscribeWireProtocol.buildSetupMessage(customVocabulary: manyTerms)
        let setup = try XCTUnwrap(setupRoot["setup"] as? [String: Any])
        XCTAssertEqual(setup["model"] as? String, "models/gemini-transcribe-live-1")

        let genConfig = try XCTUnwrap(setup["generationConfig"] as? [String: Any])
        XCTAssertEqual(genConfig["responseModalities"] as? [String], ["TEXT"])

        let iat = try XCTUnwrap(setup["inputAudioTranscription"] as? [String: Any])
        XCTAssertEqual(iat["languageCodes"] as? [String], [])
        XCTAssertNil(iat["mode"], "Must omit mode (default VERBATIM); SMART is strictly forbidden")
        XCTAssertNil(iat["wordTimestamp"], "wordTimestamp is forbidden on Live API")
        XCTAssertNil(iat["diarization"], "diarization is forbidden on Live API")
        XCTAssertNil(iat["sourceText"], "sourceText is forbidden outside SMART mode")
        XCTAssertEqual((iat["customVocabulary"] as? [String])?.count, 1_000)

        let realtimeConfig = try XCTUnwrap(setup["realtimeInputConfig"] as? [String: Any])
        let aad = try XCTUnwrap(realtimeConfig["automaticActivityDetection"] as? [String: Any])
        XCTAssertEqual(aad["disabled"] as? Bool, false)

        let resumption = try XCTUnwrap(setup["sessionResumption"] as? [String: Any])
        XCTAssertTrue(resumption.isEmpty)

        // Setup message with empty vocabulary omits `customVocabulary` key, and preserves resumption handle
        let emptyVocabSetup = try XCTUnwrap(
            GeminiTranscribeWireProtocol.buildSetupMessage(
                customVocabulary: ["a", "sk-secret"],
                resumptionHandle: "resume-handle-42"
            )["setup"] as? [String: Any]
        )
        let emptyIat = try XCTUnwrap(emptyVocabSetup["inputAudioTranscription"] as? [String: Any])
        XCTAssertNil(emptyIat["customVocabulary"])
        XCTAssertEqual((emptyVocabSetup["sessionResumption"] as? [String: Any])?["handle"] as? String, "resume-handle-42")

        // Outbound audio & audioStreamEnd frames never emit deprecated `media`
        let audioFrame = GeminiTranscribeWireProtocol.buildRealtimeAudioMessage(pcm16kData: Data([0x01, 0x02, 0x03, 0x04]))
        let rtAudio = try XCTUnwrap(audioFrame["realtimeInput"] as? [String: Any])
        XCTAssertNil(rtAudio["media"])
        XCTAssertNil(rtAudio["mediaChunks"])
        let blob = try XCTUnwrap(rtAudio["audio"] as? [String: Any])
        XCTAssertEqual(blob["mimeType"] as? String, "audio/pcm;rate=16000")
        XCTAssertEqual(blob["data"] as? String, Data([0x01, 0x02, 0x03, 0x04]).base64EncodedString())

        let endFrame = GeminiTranscribeWireProtocol.buildAudioStreamEndMessage()
        XCTAssertEqual((endFrame["realtimeInput"] as? [String: Any])?["audioStreamEnd"] as? Bool, true)

        // URL, header & secret redaction
        let wsURL = try XCTUnwrap(GeminiTranscribeWireProtocol.webSocketURL(
            baseUrl: "https://generativelanguage.googleapis.com/v1beta",
            apiKey: "AIza-secret-999"
        ))
        XCTAssertEqual(GeminiTranscribeWireProtocol.upgradeHeaders(apiKey: "AIza-secret-999")["x-goog-api-key"], "AIza-secret-999")
        let redacted = GeminiTranscribeWireProtocol.redactSecrets(in: "failed \(wsURL.absoluteString)", apiKey: "AIza-secret-999")
        XCTAssertFalse(redacted.contains("AIza-secret-999"))
        XCTAssertTrue(redacted.contains("?key=••••"))
    }

    // MARK: - 2. Server Event Parsing (camelCase + snake_case) & GoAway Silent Rollover

    func testParseCamelAndSnakeCaseEventsAndPerformSilentGoAwayRollover() async throws {
        // Parse camelCase multi-field frame
        let camelPayload = """
        {
          "setupComplete": {},
          "sessionResumptionUpdate": { "newHandle": "h-camel-1", "resumable": true },
          "goAway": { "timeLeft": "45s" },
          "serverContent": {
            "interimInputTranscription": { "text": "明天帮我" },
            "inputTranscription": { "text": "明天帮我查天气", "languageCode": "zh-CN" },
            "turnComplete": true
          }
        }
        """.data(using: .utf8)!
        let camelEvents = GeminiTranscribeWireProtocol.parseServerMessage(camelPayload)
        XCTAssertEqual(camelEvents, [
            .setupComplete,
            .sessionResumptionUpdate(handle: "h-camel-1", resumable: true),
            .goAway(timeLeftSeconds: 45),
            .interimInputTranscription("明天帮我"),
            .inputTranscription(text: "明天帮我查天气", languageCode: "zh-CN"),
            .turnComplete
        ])

        // Parse snake_case frame including generation_complete & resumable=false
        let snakePayload = """
        {
          "setup_complete": {},
          "session_resumption_update": { "new_handle": "", "resumable": false },
          "go_away": { "time_left": "12.5s" },
          "server_content": {
            "interim_input_transcription": { "text": "hello" },
            "input_transcription": { "text": "hello world", "language_code": "en-US" },
            "generation_complete": true
          }
        }
        """.data(using: .utf8)!
        let snakeEvents = GeminiTranscribeWireProtocol.parseServerMessage(snakePayload)
        XCTAssertEqual(snakeEvents, [
            .setupComplete,
            .sessionResumptionUpdate(handle: nil, resumable: false),
            .goAway(timeLeftSeconds: 12.5),
            .interimInputTranscription("hello"),
            .inputTranscription(text: "hello world", languageCode: "en-US"),
            .turnComplete
        ])

        // Live rollover test: goAway while speaking waits for utterance commit, then rolls over with handle;
        // if handle is rejected, cleanly retries without handle.
        var sockets: [MockTranscribeWebSocket] = []
        let config = IOSGeminiLiveConfiguration(
            providerId: IOSCredentialSideTable.geminiLiveCredentials,
            providerName: "Gemini Live",
            apiKey: "test-key",
            baseUrl: GeminiLiveWireProtocol.defaultApiKeyBaseUrl
        )
        let service = GeminiTranscribeLiveASRService(
            configurationProvider: { config },
            customVocabulary: ["Amber", "赵匡胤"],
            webSocketFactory: {
                let sock = MockTranscribeWebSocket()
                sockets.append(sock)
                return sock
            },
            timing: makeFastTiming()
        )

        var partials: [String] = []
        var finals: [String] = []
        service.onPartialTranscript = { partials.append($0) }
        service.onFinalTranscript = { finals.append($0) }

        service.startListening(languageCode: "zh-CN")
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(sockets.count, 1)
        sockets[0].emitJSON(["setupComplete": [:]])
        sockets[0].emitJSON(["sessionResumptionUpdate": ["newHandle": "handle-v1", "resumable": true]])

        // Interim replaces rather than appends
        sockets[0].emitJSON(["serverContent": ["interimInputTranscription": ["text": "你好"]]])
        sockets[0].emitJSON(["serverContent": ["interimInputTranscription": ["text": "你好啊"]]])
        XCTAssertEqual(partials, ["你好", "你好啊"])

        // GoAway arrives mid-utterance -> must NOT roll over until commit finishes
        sockets[0].emitJSON(["goAway": ["timeLeft": "30s"]])
        try await Task.sleep(for: .milliseconds(15))
        XCTAssertEqual(sockets.count, 1, "Rollover must wait until active speech commits")

        // Server finalizes -> merge window commits -> silent rollover opens socket #2 with handle-v1
        sockets[0].emitJSON(["serverContent": ["inputTranscription": ["text": "你好啊"]]])
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(finals, ["你好啊"])
        XCTAssertEqual(sockets.count, 2)
        let secondSetup = try XCTUnwrap(sockets[1].sentMessages.first?["setup"] as? [String: Any])
        XCTAssertEqual((secondSetup["sessionResumption"] as? [String: Any])?["handle"] as? String, "handle-v1")

        // If resumed handle fails handshake, service falls back to fresh handle-free socket #3
        sockets[1].emitJSON(["error": ["code": 400, "status": "INVALID_ARGUMENT", "message": "expired handle"]])
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(sockets.count, 3)
        let thirdSetup = try XCTUnwrap(sockets[2].sentMessages.first?["setup"] as? [String: Any])
        XCTAssertTrue(((thirdSetup["sessionResumption"] as? [String: Any]) ?? [:]).isEmpty)

        // stopListening keeps warm socket #3 open; teardown closes it
        sockets[2].emitJSON(["setupComplete": [:]])
        service.stopListening()
        XCTAssertFalse(sockets[2].closed)
        service.teardown()
        XCTAssertTrue(sockets[2].closed)
    }

    // MARK: - 3. 48 kHz Float32 / Int16 / Int32 -> 16 kHz Int16 LE Resampling & 100 ms Chunking

    func testResamplerSupportsFloat32Int16Int32AndProducesExact100msChunks() throws {
        // 48 kHz Float32 (4800 frames = 100 ms) -> exact 1 chunk of 3200 bytes (1600 Int16 LE samples)
        var floatChunker = GeminiTranscribePCM16kChunker(chunkDurationMs: 100)
        let f32Buf = try makePCMBuffer(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, frameCount: 4_800, fillValue: 0.5)
        let f32Chunks = floatChunker.append(f32Buf)
        XCTAssertEqual(f32Chunks.count, 1)
        XCTAssertEqual(f32Chunks[0].count, 3_200)
        XCTAssertNil(floatChunker.flushRemaining())
        let firstFloatSample = f32Chunks[0].withUnsafeBytes { Int16(littleEndian: $0.bindMemory(to: Int16.self)[0]) }
        XCTAssertEqual(firstFloatSample, 16_384, accuracy: 2)

        // 48 kHz Int16 (4800 frames = 100 ms) -> exact 3200 bytes
        var int16Chunker = GeminiTranscribePCM16kChunker(chunkDurationMs: 100)
        let i16Buf = try makePCMBuffer(commonFormat: .pcmFormatInt16, sampleRate: 48_000, frameCount: 4_800, fillValue: -0.25)
        let i16Chunks = int16Chunker.append(i16Buf)
        XCTAssertEqual(i16Chunks.count, 1)
        XCTAssertEqual(i16Chunks[0].count, 3_200)
        let firstI16Sample = i16Chunks[0].withUnsafeBytes { Int16(littleEndian: $0.bindMemory(to: Int16.self)[0]) }
        XCTAssertEqual(firstI16Sample, -8_192, accuracy: 4)

        // 48 kHz Int32 (4800 frames = 100 ms) -> exact 3200 bytes
        var int32Chunker = GeminiTranscribePCM16kChunker(chunkDurationMs: 100)
        let i32Buf = try makePCMBuffer(commonFormat: .pcmFormatInt32, sampleRate: 48_000, frameCount: 4_800, fillValue: 0.75)
        let i32Chunks = int32Chunker.append(i32Buf)
        XCTAssertEqual(i32Chunks.count, 1)
        XCTAssertEqual(i32Chunks[0].count, 3_200)
        let firstI32Sample = i32Chunks[0].withUnsafeBytes { Int16(littleEndian: $0.bindMemory(to: Int16.self)[0]) }
        XCTAssertEqual(firstI32Sample, 24_575, accuracy: 4)

        // 44.1 kHz Float32 (4410 frames = 100 ms) -> exact 3200 bytes
        var rate44Chunker = GeminiTranscribePCM16kChunker(chunkDurationMs: 100)
        let r44Buf = try makePCMBuffer(commonFormat: .pcmFormatFloat32, sampleRate: 44_100, frameCount: 4_410, fillValue: 0.25)
        let r44Chunks = rate44Chunker.append(r44Buf)
        XCTAssertEqual(r44Chunks.count, 1)
        XCTAssertEqual(r44Chunks[0].count, 3_200)

        // 16 kHz Int16 fast path (800 + 800 frames) -> accumulates then emits 1 chunk of 3200 bytes
        var rate16Chunker = GeminiTranscribePCM16kChunker(chunkDurationMs: 100)
        let half1 = try makePCMBuffer(commonFormat: .pcmFormatInt16, sampleRate: 16_000, frameCount: 800, fillValue: 0.5)
        let half2 = try makePCMBuffer(commonFormat: .pcmFormatInt16, sampleRate: 16_000, frameCount: 800, fillValue: 0.5)
        XCTAssertTrue(rate16Chunker.append(half1).isEmpty)
        let full = rate16Chunker.append(half2)
        XCTAssertEqual(full.count, 1)
        XCTAssertEqual(full[0].count, 3_200)
    }

    func testResamplerInterpolatesAcross44100HzTapBoundaries() throws {
        let values: [Float] = [0, 0, -0.5, 0.5, 0, 0, 0, 0, 0]
        func buffer(_ samples: ArraySlice<Float>) throws -> AVAudioPCMBuffer {
            let buffer = try makePCMBuffer(commonFormat: .pcmFormatFloat32, sampleRate: 44_100, frameCount: samples.count)
            let channel = try XCTUnwrap(buffer.floatChannelData?[0])
            for (index, sample) in samples.enumerated() { channel[index] = sample }
            return buffer
        }
        var continuous = GeminiTranscribePCM16kChunker()
        let expected = continuous.convertToPCM16k(try buffer(values[...]))
        var split = GeminiTranscribePCM16kChunker()
        var actual = split.convertToPCM16k(try buffer(values.prefix(3)))
        actual.append(split.convertToPCM16k(try buffer(values.dropFirst(3))))
        XCTAssertEqual(actual, expected)
    }

    // MARK: - 4. Hybrid VAD Zero Double-Commit, PTT Accumulation, Echo Gate & 300ms Barge-In Pre-Roll

    func testReleaseBeforeSetupFlushesAllAudioInOrderThenEndsStream() async throws {
        let socket = MockTranscribeWebSocket()
        let service = makeService(timing: makeFastTiming(setupTimeoutSeconds: 1)) { socket }
        defer { service.teardown() }
        var finals: [String] = []
        var errors: [String] = []
        service.onFinalTranscript = { finals.append($0) }
        service.onError = { errors.append($0) }
        service.setPushToTalkMode(true)
        service.startListening(languageCode: "zh-CN")
        let audio = try makePCMBuffer(commonFormat: .pcmFormatInt16, sampleRate: 16_000, frameCount: 2_000)
        service.appendAudioBuffer(audio)
        service.commitNow()
        XCTAssertTrue(errors.isEmpty)
        XCTAssertFalse(socket.didSendAudioStreamEnd)

        try await Task.sleep(for: .milliseconds(20))
        socket.audioSendDelay = .milliseconds(20)
        socket.emitJSON(["setupComplete": [:]])
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(socket.sentAudioBytes, 4_000)
        XCTAssertEqual(socket.sentMessages.count, 4)
        XCTAssertEqual((socket.sentMessages.last?["realtimeInput"] as? [String: Any])?["audioStreamEnd"] as? Bool, true)

        socket.emitJSON(["serverContent": ["inputTranscription": ["text": "第一轮"]]])
        XCTAssertEqual(finals, ["第一轮"])
    }

    func testAbandonedAudioIsolatedFromNextTurnButIdlePauseReusesConnection() async throws {
        var sockets: [MockTranscribeWebSocket] = []
        let service = makeService(timing: makeFastTiming(setupTimeoutSeconds: 1)) {
            let socket = MockTranscribeWebSocket()
            sockets.append(socket)
            return socket
        }
        defer { service.teardown() }
        var finals: [String] = []
        var partials: [String] = []
        service.onFinalTranscript = { finals.append($0) }
        service.onPartialTranscript = { partials.append($0) }
        let chunk = try makePCMBuffer(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, frameCount: 1_600)
        service.startListening(languageCode: "zh-CN")
        try await Task.sleep(for: .milliseconds(20))
        let first = try XCTUnwrap(sockets.first)
        first.emitJSON(["setupComplete": [:]])
        service.stopListening()
        service.startListening(languageCode: "zh-CN")
        XCTAssertEqual(sockets.count, 1)
        XCTAssertFalse(first.closed)

        // Mute before transcription, or after audioStreamEnd but before the server's final.
        for ending in [false, true] {
            let old = try XCTUnwrap(sockets.last)
            old.emitJSON(["sessionResumptionUpdate": ["newHandle": "abandoned", "resumable": true]])
            let lateFrame = try XCTUnwrap(old.onMessage)
            service.notifySpeechActivity(true)
            service.appendAudioBuffer(chunk)
            if ending { service.commitNow() }
            try await Task.sleep(for: .milliseconds(20))
            XCTAssertEqual(old.sentAudioBytes, 3_200)
            XCTAssertEqual(old.didSendAudioStreamEnd, ending)
            service.stopListening()
            service.startListening(languageCode: "zh-CN")
            try await Task.sleep(for: .milliseconds(20))
            let fresh = try XCTUnwrap(sockets.last)
            XCTAssertTrue(old.closed)
            XCTAssertFalse(fresh === old)
            let setup = try XCTUnwrap(fresh.sentMessages.first?["setup"] as? [String: Any])
            XCTAssertNil((setup["sessionResumption"] as? [String: Any])?["handle"])
            fresh.emitJSON(["setupComplete": [:]])
            lateFrame(try JSONSerialization.data(withJSONObject: [
                "serverContent": ["inputTranscription": ["text": "旧的授权"]]
            ]))
            try await Task.sleep(for: .milliseconds(80))
            XCTAssertTrue(partials.isEmpty)
            XCTAssertTrue(finals.isEmpty)
        }
        service.appendAudioBuffer(chunk)
        sockets.last?.emitJSON(["serverContent": ["inputTranscription": ["text": "新的问题"]]])
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(finals, ["新的问题"])
    }

    func testHybridVADWaitsForLocalSilenceAndKeepsPartialThroughEmptyFinal() async throws {
        let socket = MockTranscribeWebSocket()
        let service = makeService(timing: makeFastTiming(silenceSeconds: 0.02)) { socket }
        defer { service.teardown() }
        var finals: [String] = []
        service.onFinalTranscript = { finals.append($0) }
        service.startListening(languageCode: "zh-CN")
        try await Task.sleep(for: .milliseconds(10))
        socket.emitJSON(["setupComplete": [:]])
        service.notifySpeechActivity(true)
        socket.emitJSON(["serverContent": ["interimInputTranscription": ["text": "还在讲话"]]])
        try await Task.sleep(for: .milliseconds(45))
        XCTAssertFalse(socket.didSendAudioStreamEnd)
        service.notifySpeechActivity(false)
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertTrue(socket.didSendAudioStreamEnd)
        socket.emitJSON(["serverContent": ["inputTranscription": [:], "turnComplete": true]])
        XCTAssertTrue(finals.isEmpty)
        try await Task.sleep(for: .milliseconds(90))
        XCTAssertEqual(finals, ["还在讲话"])
    }

    func testEmptyInterimDoesNotErasePendingSpeechDuringPatienceWindow() async throws {
        let socket = MockTranscribeWebSocket()
        let service = makeService(timing: makeFastTiming(silenceSeconds: 0.02)) { socket }
        defer { service.teardown() }
        var finals: [String] = []
        service.onFinalTranscript = { finals.append($0) }
        service.setEndpointSilenceFloor(0.15)
        service.startListening(languageCode: "zh-CN")
        try await Task.sleep(for: .milliseconds(20))
        socket.emitJSON(["setupComplete": [:]])
        service.notifySpeechActivity(true)
        socket.emitJSON(["serverContent": ["interimInputTranscription": ["text": "还有一句"]]])
        service.notifySpeechActivity(false)
        socket.emitJSON(["serverContent": ["interimInputTranscription": [:], "inputTranscription": [:]]])
        for _ in 0..<30 where finals.isEmpty {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(finals, ["还有一句"])
    }

    func testGoAwayInSameFrameDoesNotDiscardFinalOrAnExistingHandle() async throws {
        let first = MockTranscribeWebSocket()
        let next = MockTranscribeWebSocket()
        var sockets = [first, next]
        let service = makeService(timing: makeFastTiming()) { sockets.removeFirst() }
        defer { service.teardown() }
        var finals: [String] = []
        service.onFinalTranscript = { finals.append($0) }
        service.startListening(languageCode: "zh-CN")
        try await Task.sleep(for: .milliseconds(10))
        first.emitJSON(["setupComplete": [:], "sessionResumptionUpdate": ["newHandle": "previous-handle"]])
        first.emitJSON([
            "sessionResumptionUpdate": [:],
            "goAway": ["timeLeft": "10s"],
            "serverContent": ["inputTranscription": ["text": "最后一句"]]
        ])
        XCTAssertFalse(first.closed)
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(finals, ["最后一句"])
        XCTAssertTrue(first.closed)
        let setup = next.sentMessages.first?["setup"] as? [String: Any]
        XCTAssertEqual((setup?["sessionResumption"] as? [String: Any])?["handle"] as? String, "previous-handle")
    }

    func testSetupSendHTTP404ImmediatelyFallsBackToSystem() async throws {
        let socket = MockTranscribeWebSocket()
        socket.sendError = .connectionClosed("HTTP 404 · The server rejected the upgrade", recoverable: false)
        let service = makeService(timing: makeFastTiming()) { socket }
        defer { service.teardown() }
        var notices: [String] = []
        service.onFallbackToSystemRequested = { notices.append($0) }
        service.startListening(languageCode: "zh-CN")
        try await Task.sleep(for: .milliseconds(25))
        XCTAssertEqual(notices, [GeminiTranscribeWireProtocol.unsupportedEndpointNotice])
        XCTAssertTrue(socket.closed)
    }

    func testHybridVADZeroDoubleCommitPTTAccumulationAndSpeakingPreRollGate() async throws {
        var sockets: [MockTranscribeWebSocket] = []
        let config = IOSGeminiLiveConfiguration(
            providerId: IOSCredentialSideTable.geminiLiveCredentials,
            providerName: "Gemini Live",
            apiKey: "test-key",
            baseUrl: GeminiLiveWireProtocol.defaultApiKeyBaseUrl
        )
        let service = GeminiTranscribeLiveASRService(
            configurationProvider: { config },
            customVocabulary: ["Amber"],
            webSocketFactory: {
                let sock = MockTranscribeWebSocket()
                sockets.append(sock)
                return sock
            },
            timing: makeFastTiming(
                mergeWindowSeconds: 0.04,
                streamEndFallbackSeconds: 0.07,
                silenceSeconds: 0.04
            )
        )

        var finals: [String] = []
        service.onFinalTranscript = { finals.append($0) }

        // Start & complete setup
        service.startListening(languageCode: "zh-CN")
        try await Task.sleep(for: .milliseconds(20))
        var sock = try XCTUnwrap(sockets.first)
        sock.emitJSON(["setupComplete": [:]])

        // 4A. Path 2 (client silence -> sends audioStreamEnd -> server replies with inputTranscription + turnComplete -> commits ONCE)
        sock.emitJSON(["serverContent": ["interimInputTranscription": ["text": "帮我定闹钟"]]])
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertTrue(sock.didSendAudioStreamEnd, "Client silence must send realtimeInput.audioStreamEnd=true")
        sock.emitJSON([
            "serverContent": [
                "inputTranscription": ["text": "帮我定明天八点闹钟"],
                "turnComplete": true
            ]
        ])
        // Late duplicate frame for same utterance must be ignored
        sock.emitJSON(["serverContent": ["inputTranscription": ["text": "迟到重复包"]]])
        try await Task.sleep(for: .milliseconds(90))
        XCTAssertEqual(finals, ["帮我定明天八点闹钟"])

        // 4B. Path 2 fallback timeout (server silent > 600ms -> commits interim once, late server packet dropped)
        sock.resetSentLog()
        service.startListening(languageCode: "zh-CN")
        sock.emitJSON(["serverContent": ["interimInputTranscription": ["text": "超时兜底一句"]]])
        try await Task.sleep(for: .milliseconds(160))
        XCTAssertEqual(finals, ["帮我定明天八点闹钟", "超时兜底一句"])
        sock.emitJSON(["serverContent": ["inputTranscription": ["text": "超时后迟到定稿"]]])
        XCTAssertEqual(finals.count, 2, "Late server response after fallback commit must never double-commit")

        // 4C. PTT mode accumulates multiple inputTranscription segments until commitNow()
        let abandonedSocket = sock
        service.setPushToTalkMode(true)
        service.startListening(languageCode: "zh-CN")
        sock = try XCTUnwrap(sockets.last)
        XCTAssertTrue(abandonedSocket.closed)
        XCTAssertFalse(sock === abandonedSocket)
        abandonedSocket.emitJSON(["serverContent": ["inputTranscription": ["text": "下一轮开始后收到的旧定稿"]]])
        sock.emitJSON(["setupComplete": [:]])
        sock.emitJSON(["serverContent": ["inputTranscription": ["text": "第一句"]]])
        try await Task.sleep(for: .milliseconds(70))
        XCTAssertEqual(finals.count, 2, "PTT must NOT commit early on server segment finalization")
        sock.emitJSON(["serverContent": ["inputTranscription": ["text": "第二句"]]])
        service.commitNow()
        try await Task.sleep(for: .milliseconds(15))
        XCTAssertTrue(sock.didSendAudioStreamEnd)
        sock.emitJSON(["serverContent": ["turnComplete": true]])
        XCTAssertEqual(finals, ["帮我定明天八点闹钟", "超时兜底一句", "第一句第二句"])

        // 4D. .speaking echo gate & 300ms barge-in pre-roll buffer
        sock.resetSentLog()
        service.setPushToTalkMode(false)
        service.setAgentSpeaking(true, allowAutoBargeIn: false)
        service.startListening(languageCode: "zh-CN")
        let chunk100ms = try makePCMBuffer(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, frameCount: 4_800, fillValue: 0.4)
        service.appendAudioBuffer(chunk100ms)
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(sock.sentAudioBytes, 0, "Speaking with barge-in disabled must upload zero PCM")

        // Speaking with auto barge-in enabled: buffers up to 300ms (9,600 bytes) locally, uploads zero until barge-in
        service.setAgentSpeaking(true, allowAutoBargeIn: true)
        service.startListening(languageCode: "zh-CN")
        for _ in 0..<5 {
            service.appendAudioBuffer(chunk100ms) // 500ms total -> ring caps at 300ms (9,600 B)
        }
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(sock.sentAudioBytes, 0, "Must not stream background/TTS tail before barge-in triggers")

        // Trigger barge-in -> flushes exact 300ms pre-roll (9,600 bytes) + subsequent live audio
        service.notifyBargeInDetected()
        service.appendAudioBuffer(chunk100ms) // +100ms (3,200 B)
        sock.emitJSON(["serverContent": ["interimInputTranscription": ["text": "我想打断一下"]]])
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(sock.sentAudioBytes, 9_600 + 3_200)
        XCTAssertFalse(sock.didSendAudioStreamEnd)

        service.teardown()
    }

    // MARK: - 5. Key Reuse Priority, Settings Compat, Permission Gating & Graceful Fallback

    func testKeyReusePriorityAndSettingsModeBackwardCompatibility() throws {
        let store = makeIsolatedSettingsStore()

        // 1. Unknown raw ASR mode safely decodes to .onDevicePreferred
        let unknownJSON = Data(#"{"asrMode":"future_unknown_asr"}"#.utf8)
        let decoded = try JSONDecoder().decode(IOSVoiceSettings.self, from: unknownJSON)
        XCTAssertEqual(decoded.asrMode, .onDevicePreferred)

        // 2. Round-trip gemini_transcribe_live
        var prefs = store.voiceSettings
        prefs.asrMode = .geminiTranscribeLive
        store.voiceSettings = prefs
        XCTAssertEqual(store.voiceSettings.asrMode, .geminiTranscribeLive)
        XCTAssertEqual(IOSVoiceASRMode.selectableCases(current: .onDevicePreferred), [.onDevicePreferred, .geminiTranscribeLive, .qwenAudio4ASR])
        XCTAssertEqual(IOSVoiceASRMode.selectableCases(current: .cloudOpenAI), [.onDevicePreferred, .geminiTranscribeLive, .qwenAudio4ASR, .cloudOpenAI])

        // 3. No key -> nil
        XCTAssertNil(store.resolvedGeminiLiveConfiguration())

        // 4. Gemini chat provider API key fallback
        let googleProvider = ProviderSetting.Google(
            id: KotlinUuid.companion.random(),
            enabled: true,
            name: "Google Gemini",
            models: [],
            balanceOption: BalanceOption(enabled: false, apiPath: "", resultPath: ""),
            builtIn: false,
            descriptionText: nil,
            shortDescriptionText: nil,
            apiKey: "chat-gemini-key",
            baseUrl: "https://generativelanguage.googleapis.com/v1beta",
            vertexAI: false,
            useServiceAccount: false,
            privateKey: "",
            serviceAccountEmail: "",
            location: "us-central1",
            projectId: "",
            authMode: GoogleAuthMode.apiKey
        )
        _ = store.addProvider(googleProvider)
        let fromChat = try XCTUnwrap(store.resolvedGeminiLiveConfiguration())
        XCTAssertEqual(fromChat.apiKey, "chat-gemini-key")
        XCTAssertEqual(fromChat.providerName, "Google Gemini")

        // 5. Dedicated voice Keychain slot overrides Gemini chat provider
        try store.saveGeminiLiveConfiguration(apiKey: "dedicated-voice-key", baseUrl: "https://relay.example.com/v1beta")
        let fromVoiceSlot = try XCTUnwrap(store.resolvedGeminiLiveConfiguration())
        XCTAssertEqual(fromVoiceSlot.providerId, IOSCredentialSideTable.geminiLiveCredentials)
        XCTAssertEqual(fromVoiceSlot.apiKey, "dedicated-voice-key")
        XCTAssertEqual(fromVoiceSlot.baseUrl, "https://relay.example.com/v1beta")
    }

    func testPushToTalkStopsDelegationCaptureAndOnlyForwardsFramesDuringPress() async throws {
        let store = makeIsolatedSettingsStore()
        try store.saveGeminiLiveConfiguration(apiKey: "test-key", baseUrl: GeminiLiveWireProtocol.defaultApiKeyBaseUrl)
        var prefs = store.voiceSettings
        prefs.asrMode = .geminiTranscribeLive
        store.voiceSettings = prefs
        let vm = ChatViewModel(settingsStore: SettingsStore(userDefaults: store.defaults), sharedSettings: store)
        let pipeline = StubTranscribePipeline()
        let asr = StubFallbackCapableASR()
        let transport = StubTranscribeTransport()
        let session = VoiceCallSession(
            permissionChecker: RecordingPermissionChecker(),
            audioPipeline: pipeline,
            asrFactory: { mode in
                XCTAssertEqual(mode, .geminiTranscribeLive)
                return asr
            },
            transportFactory: { transport },
            postCallDigestEnabled: false
        )
        await session.startCall(viewModel: vm, sharedSettings: store)
        defer { session.endCall() }

        asr.onFinalTranscript?("帮我查一下日程")
        transport.hasActiveDelegation = true
        for _ in 0..<50 where asr.startCount < 2 {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(asr.startCount, 2)
        transport.callbacks?.onStatusChanged("查看日程", true)
        XCTAssertEqual(session.phase, .acting)
        let audio = try makePCMBuffer(commonFormat: .pcmFormatInt16, sampleRate: 16_000, frameCount: 1_600)
        pipeline.onAudioBuffer?(audio)
        XCTAssertEqual(asr.buffers, 1)

        let stops = asr.stopCount
        session.updateInterruptMode(.pushToTalk)
        XCTAssertEqual(asr.stopCount, stops + 1)
        XCTAssertTrue(pipeline.isMuted)
        // Simulate a tap callback already queued before the pipeline was muted.
        pipeline.onAudioBuffer?(audio)
        XCTAssertEqual(asr.buffers, 1)
        session.beginPushToTalk()
        XCTAssertFalse(pipeline.isMuted)
        pipeline.onAudioBuffer?(audio)
        session.endPushToTalk()
        XCTAssertTrue(pipeline.isMuted)
        pipeline.onAudioBuffer?(audio)
        XCTAssertEqual(asr.buffers, 2)
        XCTAssertEqual(asr.commitCount, 1)

        session.updateInterruptMode(.auto)
        XCTAssertFalse(pipeline.isMuted)
        pipeline.onAudioBuffer?(audio)
        XCTAssertEqual(asr.buffers, 3)
    }

    func testVoiceCallSessionSkipsSpeechPermissionWithValidKeyAndFallsBackGracefullyOnMissingKeyOr401() async throws {
        try await checkStreamingPermissionFallback(.geminiTranscribeLive)
    }

    func testQwenAudio4ASRPermissionAndFallback() async throws {
        try await checkStreamingPermissionFallback(.qwenAudio4ASR)
    }

    private func checkStreamingPermissionFallback(_ selection: IOSVoiceASRMode) async throws {
        let missingNotice = selection == .qwenAudio4ASR ? QwenAudio4ASRWireProtocol.Failure.missingKey.notice : GeminiTranscribeWireProtocol.missingKeyNotice
        let invalidNotice = selection == .qwenAudio4ASR ? QwenAudio4ASRWireProtocol.Failure.invalidKey.notice : GeminiTranscribeWireProtocol.invalidKeyNotice
        let store = makeIsolatedSettingsStore()
        var prefs = store.voiceSettings
        prefs.callEngineMode = .cascaded
        prefs.asrMode = selection
        store.voiceSettings = prefs

        let vm = ChatViewModel(
            settingsStore: SettingsStore(userDefaults: store.defaults),
            sharedSettings: store
        )

        // Case A: Missing Key -> downgrades to system ASR (without mutating preference), requests speech permission, shows notice
        let missingKeyPerm = RecordingPermissionChecker()
        let missingKeySession = VoiceCallSession(
            permissionChecker: missingKeyPerm,
            audioPipeline: StubTranscribePipeline(),
            ttsPlayer: IOSTTSPlayer(),
            asrFactory: { mode in
                XCTAssertEqual(mode, .onDevicePreferred)
                return StubFallbackCapableASR()
            },
            transportFactory: { StubTranscribeTransport() },
            postCallDigestEnabled: false
        )
        await missingKeySession.startCall(viewModel: vm, sharedSettings: store)
        XCTAssertEqual(missingKeySession.phase, .listening)
        XCTAssertEqual(missingKeyPerm.requestedRequireSpeechRecognition, [true])
        XCTAssertEqual(missingKeySession.fallbackNotice, missingNotice)
        XCTAssertEqual(store.voiceSettings.asrMode, selection, "Fallback must not mutate saved user preference")
        missingKeySession.endCall()

        // Case B: Valid Key -> does NOT request SFSpeechRecognizer permission (requireSpeechRecognition == false)
        if selection == .qwenAudio4ASR {
            try store.saveDashScopeRealtime(apiKey: "fixture-key", baseUrl: "https://dashscope.aliyuncs.com")
        } else {
            try store.saveGeminiLiveConfiguration(apiKey: "valid-gemini-key", baseUrl: GeminiLiveWireProtocol.defaultApiKeyBaseUrl)
        }
        let validKeyPerm = RecordingPermissionChecker()
        var capturedModes: [IOSVoiceASRMode] = []
        var firstASR: StubFallbackCapableASR?
        let validKeySession = VoiceCallSession(
            permissionChecker: validKeyPerm,
            audioPipeline: StubTranscribePipeline(),
            ttsPlayer: IOSTTSPlayer(),
            asrFactory: { mode in
                capturedModes.append(mode)
                let stub = StubFallbackCapableASR()
                if firstASR == nil { firstASR = stub }
                return stub
            },
            transportFactory: { StubTranscribeTransport() },
            postCallDigestEnabled: false
        )
        await validKeySession.startCall(viewModel: vm, sharedSettings: store)
        XCTAssertEqual(validKeySession.phase, .listening)
        XCTAssertEqual(validKeyPerm.requestedRequireSpeechRecognition, [false])
        XCTAssertEqual(capturedModes, [selection])

        // Case C: Runtime 401 triggers onFallbackToSystemRequested -> tears down old ASR, requests speech permission, swaps to system ASR
        firstASR?.onFallbackToSystemRequested?(invalidNotice)
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertEqual(firstASR?.teardownCount, 1)
        XCTAssertEqual(validKeyPerm.requestedRequireSpeechRecognition, [false, true])
        XCTAssertEqual(capturedModes, [selection, .onDevicePreferred])
        XCTAssertEqual(validKeySession.fallbackNotice, invalidNotice)
        validKeySession.endCall()

        firstASR = nil
        await validKeySession.startCall(viewModel: vm, sharedSettings: store)
        validKeyPerm.granted = false
        firstASR?.onFallbackToSystemRequested?(GeminiTranscribeWireProtocol.networkFallbackNotice)
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertEqual(validKeySession.phase, .failed)
        XCTAssertEqual(validKeySession.errorMessage, GeminiTranscribeWireProtocol.systemUnavailableNotice)
        XCTAssertTrue(validKeySession.requiresSettingsRedirect)
        validKeySession.endCall()
    }

    func testGeminiServiceAuthAndNetworkFallback() async throws {
        let store = makeIsolatedSettingsStore()
        try store.saveGeminiLiveConfiguration(apiKey: "valid-gemini-key", baseUrl: GeminiLiveWireProtocol.defaultApiKeyBaseUrl)
        // Case D: Direct service 401 & 3x network drop error classification
        var fallbackNotices: [String] = []
        var sockets: [MockTranscribeWebSocket] = []
        let service = GeminiTranscribeLiveASRService(
            configurationProvider: { store.resolvedGeminiLiveConfiguration() },
            webSocketFactory: {
                let s = MockTranscribeWebSocket()
                sockets.append(s)
                return s
            },
            timing: makeFastTiming()
        )
        service.onFallbackToSystemRequested = { fallbackNotices.append($0) }
        service.startListening(languageCode: "zh-CN")
        try await Task.sleep(for: .milliseconds(20))
        sockets[0].emitJSON(["error": ["code": 401, "status": "UNAUTHENTICATED", "message": "API key not valid"]])
        XCTAssertEqual(fallbackNotices, [GeminiTranscribeWireProtocol.invalidKeyNotice])
        service.teardown()

        // 3 consecutive recoverable drops -> fallback with networkFallbackNotice
        var netNotices: [String] = []
        var netSockets: [MockTranscribeWebSocket] = []
        let netService = GeminiTranscribeLiveASRService(
            configurationProvider: { store.resolvedGeminiLiveConfiguration() },
            webSocketFactory: {
                let s = MockTranscribeWebSocket()
                netSockets.append(s)
                return s
            },
            timing: makeFastTiming(reconnectBackoffSeconds: [0.01, 0.01, 0.01])
        )
        netService.onFallbackToSystemRequested = { netNotices.append($0) }
        netService.startListening(languageCode: "zh-CN")
        for attempt in 0..<4 {
            try await Task.sleep(for: .milliseconds(30))
            if attempt < netSockets.count {
                netSockets[attempt].simulateClose(detail: "WS 1006 network lost", recoverable: true)
            }
        }
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertEqual(netSockets.count, 4, "Initial connect + 3 backoff retries before fallback")
        XCTAssertEqual(netNotices, [GeminiTranscribeWireProtocol.networkFallbackNotice])
        netService.teardown()
    }

    func testServerFinalMergeWindowDefaultAndEndpointSilenceFloor() async throws {
        XCTAssertEqual(GeminiTranscribeLiveASRService.TimingConfig().serverFinalMergeWindowSeconds, 0.55, accuracy: 0.001)

        var sockets: [MockTranscribeWebSocket] = []
        let service = makeService(timing: makeFastTiming(mergeWindowSeconds: 0.04, silenceSeconds: 0.05)) {
            let s = MockTranscribeWebSocket()
            sockets.append(s)
            return s
        }
        var finals: [String] = []
        service.onFinalTranscript = { finals.append($0) }
        service.onError = { XCTFail("Unexpected error: \($0)") }

        service.setEndpointSilenceFloor(0.35)
        service.startListening(languageCode: "zh-CN")
        try await Task.sleep(for: .milliseconds(20))
        let socket = try XCTUnwrap(sockets.first)
        socket.emitJSON(["setupComplete": [:]])

        // 1. Server final merge window respects endpointSilenceFloorSeconds and merges continuation.
        socket.emitJSON(["serverContent": ["inputTranscription": ["text": "我想说"]]])
        try await Task.sleep(for: .milliseconds(140))
        XCTAssertTrue(finals.isEmpty, "Must hold server final past 40ms merge window while 350ms patience floor is active")

        service.notifySpeechActivity(true)
        socket.emitJSON(["serverContent": ["inputTranscription": ["text": "后面那句"]]])
        service.notifySpeechActivity(false)
        try await Task.sleep(for: .milliseconds(140))
        XCTAssertTrue(finals.isEmpty)

        for _ in 0..<25 where finals.isEmpty {
            try await Task.sleep(for: .milliseconds(30))
        }
        XCTAssertEqual(finals, ["我想说后面那句"])

        // 2. Client silence timer (interim path) also respects endpointSilenceFloorSeconds.
        socket.resetSentLog()
        service.startListening(languageCode: "zh-CN")
        service.notifySpeechActivity(true)
        socket.emitJSON(["serverContent": ["interimInputTranscription": ["text": "先等等"]]])
        service.notifySpeechActivity(false)
        try await Task.sleep(for: .milliseconds(140))
        XCTAssertFalse(socket.didSendAudioStreamEnd, "Interim silence timer must wait for 350ms patience floor")

        for _ in 0..<25 where !socket.didSendAudioStreamEnd {
            try await Task.sleep(for: .milliseconds(30))
        }
        XCTAssertTrue(socket.didSendAudioStreamEnd)
        socket.emitJSON(["serverContent": ["inputTranscription": ["text": "先等等再说"]]])
        for _ in 0..<20 where finals.count < 2 {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(finals, ["我想说后面那句", "先等等再说"])

        // 3. Resetting floor to 0 restores fast 40ms merge window.
        service.setEndpointSilenceFloor(0)
        service.startListening(languageCode: "zh-CN")
        socket.emitJSON(["serverContent": ["inputTranscription": ["text": "恢复节奏"]]])
        for _ in 0..<15 where finals.count < 3 {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(finals, ["我想说后面那句", "先等等再说", "恢复节奏"])
        service.teardown()
    }
}

// MARK: - Test Doubles

@MainActor
private final class MockTranscribeWebSocket: GeminiLiveWebSocketTransporting {
    var onMessage: ((Data) -> Void)?
    var onClosed: ((String, Bool) -> Void)?

    private(set) var connectedURL: URL?
    private(set) var connectedHeaders: [String: String] = [:]
    private(set) var sentMessages: [[String: Any]] = []
    private(set) var closed = false
    var audioSendDelay: Duration?
    var sendError: GeminiLiveError?

    var didSendAudioStreamEnd: Bool {
        sentMessages.contains { (($0["realtimeInput"] as? [String: Any])?["audioStreamEnd"] as? Bool) == true }
    }

    var sentAudioBytes: Int {
        sentMessages.reduce(0) { total, msg in
            guard let rt = msg["realtimeInput"] as? [String: Any],
                  let audio = rt["audio"] as? [String: Any],
                  let b64 = audio["data"] as? String,
                  let data = Data(base64Encoded: b64) else {
                return total
            }
            return total + data.count
        }
    }

    func resetSentLog() {
        sentMessages.removeAll()
    }

    func connect(url: URL, headers: [String: String]) async throws {
        connectedURL = url
        connectedHeaders = headers
        closed = false
    }

    func send(jsonObject: [String: Any]) async throws {
        if let sendError { throw sendError }
        if let audioSendDelay, (jsonObject["realtimeInput"] as? [String: Any])?["audio"] != nil {
            try await Task.sleep(for: audioSendDelay)
        }
        sentMessages.append(jsonObject)
    }

    func close() {
        closed = true
    }

    func emitJSON(_ object: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: object) else { return }
        onMessage?(data)
    }

    func simulateClose(detail: String, recoverable: Bool) {
        closed = true
        onClosed?(detail, recoverable)
    }
}

@MainActor
private final class RecordingPermissionChecker: VoiceCallPermissionChecking {
    var granted = true
    var requestedRequireSpeechRecognition: [Bool] = []

    func ensurePermissions(requireSpeechRecognition: Bool) async -> (granted: Bool, message: String?, needsSettings: Bool) {
        requestedRequireSpeechRecognition.append(requireSpeechRecognition)
        return (granted, granted ? nil : "无权限", !granted)
    }

    func openAppSettings() {}
}

@MainActor
private final class StubTranscribePipeline: VoiceAudioPipelineControlling {
    var currentRoute: VoiceAudioRoute = .headphones
    var supportsAutomaticBargeIn = true
    var isMuted = false
    var onAudioBuffer: ((AVAudioPCMBuffer) -> Void)?
    var onInputLevelChanged: ((Float) -> Void)?
    var onSpeechActivityChanged: ((Bool) -> Void)?
    var onBargeInDetected: (() -> Void)?
    var onRouteChanged: ((VoiceAudioRoute) -> Void)?
    var onSessionInterrupted: ((Bool) -> Void)?

    func start() async throws {}
    func stop() {}
    func setMuted(_ muted: Bool) { isMuted = muted }
    func setAgentSpeaking(_ speaking: Bool, allowAutoBargeIn: Bool) {}
    func playReadyCue() {}
    func playSubtleThinkingCue() {}
}

@MainActor
private final class StubFallbackCapableASR: VoiceASRServiceProtocol {
    var onPartialTranscript: ((String) -> Void)?
    var onFinalTranscript: ((String) -> Void)?
    var onError: ((String) -> Void)?
    var onFallbackToSystemRequested: ((String) -> Void)?
    var startCount = 0
    var stopCount = 0
    var buffers = 0
    var commitCount = 0
    var teardownCount = 0

    func startListening(languageCode: String) { startCount += 1 }
    func appendAudioBuffer(_ buffer: AVAudioPCMBuffer) { buffers += 1 }
    func notifySpeechActivity(_ isSpeaking: Bool) {}
    func commitNow() { commitCount += 1 }
    func stopListening() { stopCount += 1 }
    func teardown() { teardownCount += 1 }
}

@MainActor
private final class StubTranscribeTransport: VoiceCallTransport {
    let transportName = "stub"
    var hasActiveDelegation = false
    var callbacks: VoiceCallTransportCallbacks?
    func attach(callbacks: VoiceCallTransportCallbacks) { self.callbacks = callbacks }
    func submitUserUtterance(_ text: String) async throws {}
    func cancelCurrentTurn() {}
    func stop() {}
}
