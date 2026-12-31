import CoreLocation
import AVFoundation
import Foundation
import XCTest
@testable import AmberMac

@MainActor
final class DesktopVoiceAndRealtimeTests: XCTestCase {
    func testLocationOptionsAllowEmptyInputAndRejectMalformedJSON() throws {
        XCTAssertNil(try XCTUnwrap(CurrentLocationTool.Options.parse("  ")).precision)
        XCTAssertNil(CurrentLocationTool.Options.parse("{"))
        XCTAssertNil(CurrentLocationTool.Options.parse(#"{"precision":"invalid"}"#))
        XCTAssertEqual(CurrentLocationTool.Options.parse(#"{"refresh":true}"#)?.refresh, true)
    }

    func testApproximateLocationDoesNotDisclosePreciseCache() throws {
        let location = CLLocation(latitude: 31.2304, longitude: 121.4737)
        let fix = CurrentLocationTool.Fix(location: location, precise: true, address: ["street": "南京东路"])
        let raw = fix.output(precise: false, includeAddress: true, cached: true)
        let coarse = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any])
        XCTAssertEqual(coarse["precision"] as? String, "approximate")
        XCTAssertEqual(coarse["longitude"] as? Double, 121.47)
        XCTAssertNil(coarse["street"])
        XCTAssertFalse(fix.usable(at: location.timestamp.addingTimeInterval(61), precise: false))
    }

    func testCurrentLocationIsReadOnlyAndResident() throws {
        let tools = DesktopToolRegistry.agentDeclarations(toolsEnabled: true, subagentsEnabled: false)
        let tool = try XCTUnwrap(tools.first { $0.name == "get_current_location" })
        XCTAssertFalse(tool.needsApproval)
        XCTAssertEqual(tool.parametersJSON, CurrentLocationTool.schema)
        XCTAssertEqual(DesktopToolRegistry.effect(for: tool.name, arguments: "{}"), .pure)
        XCTAssertTrue(DesktopSkillToolScope().permits(tool.name))
    }

    func testPeerVoiceInstructionsAndRemoteHeadersSurviveGrouping() {
        let instructions = DesktopCodexRealtimePromptBuilder.buildInstructions(agentName: "Amber")
        XCTAssertTrue(instructions.contains("delegate_to_main_brain"))
        XCTAssertTrue(instructions.contains("异步回执会自动推送"))
        XCTAssertTrue(instructions.contains("get_current_location"))
        let messages: [DesktopMessage] = [
            DesktopMessage(role: .assistant, text: "A"),
            .remoteAssistantReply(resultID: "1", sourceLabel: "M261DB", text: "B"),
            .remoteAssistantReply(resultID: "2", sourceLabel: "iPhone", text: "C")
        ]
        let rows = DesktopTranscriptTurnGrouping.projectRows(messages: messages, hidesToolCalls: true,
                                                             activeOwnedGroups: [messages.map(\.id)])
        XCTAssertEqual(rows.map { $0.element.remoteSourceLabel }, [nil, "M261DB", "iPhone"])
    }


    override func tearDown() async throws {
        VoiceCallRuntimeRegistry.shared.resetForTesting()
        try await super.tearDown()
    }

    // MARK: - Helpers & Stubs

    func makeSettings(
        defaults: UserDefaults? = nil,
        credentials: DesktopMemoryCredentials = DesktopMemoryCredentials(),
        voiceSecrets: DesktopMemoryVoiceSecretStore = DesktopMemoryVoiceSecretStore(),
        codexTokens: [String: IOSCodexAuthTokens] = [:],
        siwcCreds: [String: DesktopSIWCCredentials] = [:]
    ) -> DesktopSettings {
        DesktopSettings(
            defaults: defaults ?? UserDefaults(suiteName: "amber.mac.voice.tests.\(UUID().uuidString)")!,
            credentials: credentials,
            voiceSecrets: voiceSecrets,
            loadCodexTokens: { codexTokens[$0] },
            loadSIWCCredentials: { siwcCreds[$0] }
        )
    }

    struct StubCredentialProvider: CodexRealtimeCredentialProviding {
        let handler: @Sendable (Bool) async throws -> CodexRealtimeCredentials

        init(result: Result<CodexRealtimeCredentials, Error>) {
            self.handler = { _ in try result.get() }
        }

        init(handler: @escaping @Sendable (Bool) async throws -> CodexRealtimeCredentials) {
            self.handler = handler
        }

        func resolveCredentials(forceRefresh: Bool) async throws -> CodexRealtimeCredentials {
            try await handler(forceRefresh)
        }
    }

    actor StubHTTPTransport: CodexRealtimeHTTPTransport {
        private var responses: [(Data, HTTPURLResponse)]
        private(set) var requests: [URLRequest] = []

        init(responses: [(Data, HTTPURLResponse)]) {
            self.responses = responses
        }

        func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            requests.append(request)
            guard !responses.isEmpty else {
                throw CodexRealtimeError.httpFailure(statusCode: 500, message: "No stubbed response")
            }
            return responses.removeFirst()
        }

        func recordedRequests() -> [URLRequest] { requests }
    }

    actor SleepRecorder {
        private var delays: [Int] = []
        func record(_ ms: Int) { delays.append(ms) }
        func recorded() -> [Int] { delays }
    }

    final class FakeWebSocketConnection: CodexRealtimeWebSocketConnection, @unchecked Sendable {
        private let lock = NSLock()
        private var incoming: [String] = []
        private var waitingContinuation: CheckedContinuation<String, Error>?
        private var closed = false
        private var sentMessages: [String] = []

        func pushIncoming(_ text: String) {
            let cont: CheckedContinuation<String, Error>? = lock.withLock {
                if let waiting = waitingContinuation {
                    waitingContinuation = nil
                    return waiting
                }
                incoming.append(text)
                return nil
            }
            cont?.resume(returning: text)
        }

        func recordedSent() -> [String] {
            lock.withLock { sentMessages }
        }

        func sendText(_ text: String) async throws {
            let isClosed = lock.withLock { () -> Bool in
                if closed { return true }
                sentMessages.append(text)
                return false
            }
            if isClosed {
                throw CodexRealtimeError.sidebandNotConnected
            }
        }

        func receiveText() async throws -> String {
            try await withCheckedThrowingContinuation { cont in
                let immediate: Result<String, Error>? = lock.withLock {
                    if !incoming.isEmpty {
                        return .success(incoming.removeFirst())
                    }
                    if closed {
                        return .failure(CancellationError())
                    }
                    waitingContinuation = cont
                    return nil
                }
                if let immediate {
                    cont.resume(with: immediate)
                }
            }
        }

        func close(code: URLSessionWebSocketTask.CloseCode) {
            let cont: CheckedContinuation<String, Error>? = lock.withLock {
                closed = true
                let waiting = waitingContinuation
                waitingContinuation = nil
                return waiting
            }
            cont?.resume(throwing: CancellationError())
        }
    }

    actor ScriptedWebSocketConnector: CodexRealtimeWebSocketConnector {
        private var outcomes: [Result<any CodexRealtimeWebSocketConnection, Error>]
        private var requests: [URLRequest] = []

        init(outcomes: [Result<any CodexRealtimeWebSocketConnection, Error>]) {
            self.outcomes = outcomes
        }

        func connect(request: URLRequest) async throws -> any CodexRealtimeWebSocketConnection {
            requests.append(request)
            guard !outcomes.isEmpty else {
                throw CodexRealtimeWebSocketConnectError.transport("No scripted outcome")
            }
            return try outcomes.removeFirst().get()
        }

        func capturedRequests() -> [URLRequest] { requests }
    }

    @MainActor
    final class StubPeerEngine: CodexRealtimePeerConnectionEngine {
        var onConnectionLost: ((String) -> Void)?
        var onRouteChanged: ((VoiceAudioRoute) -> Void)?
        var connectCalls: [Bool] = []
        var failFirstNonDirect = false
        var offerSDPToEmit = "v=0\r\no=- 1 2 IN IP4 127.0.0.1\r\ns=-\r\nt=0 0\r\n"
        var receivedAnswerSDPs: [String] = []
        var closeCount = 0

        func connect(direct: Bool, exchangeOffer: @escaping (String) async throws -> String) async throws {
            connectCalls.append(direct)
            if !direct && failFirstNonDirect {
                throw CodexRealtimeError.webRTCFailure("simulated VPN ICE failure")
            }
            let answer = try await exchangeOffer(offerSDPToEmit)
            receivedAnswerSDPs.append(answer)
        }

        func setInputMuted(_ muted: Bool) {}
        func setRemoteVolume(_ value: Double) {}
        func toggleSpeakerRoute() {}
        func currentAudioRoute() -> VoiceAudioRoute { .speaker }
        var inputLevel: Float = 0.1
        var outputLevel: Float = 0.2
        func pollAudioLevels() async -> CodexRealtimeAudioLevels { CodexRealtimeAudioLevels(inputLevel: inputLevel, outputLevel: outputLevel) }
        func close() { closeCount += 1 }
    }

    @MainActor
    final class StubDelegationExecutor: CodexRealtimeDelegationExecuting {
        var receivedPrompts: [String] = []
        var resultText: String = "主脑已完成查询"
        var cancelCount = 0

        func executeDelegation(prompt: String, onStatus: @escaping @MainActor (String?) -> Void) async throws -> String {
            receivedPrompts.append(prompt)
            onStatus("正在调用检索工具…")
            return resultText
        }

        func cancelActiveDelegation() {
            cancelCount += 1
        }
    }

    final class StubSpeechBackend: DesktopSpeechBackend {
        var requests: [DesktopSpeechRequest] = []
        var heldCompletion: (() -> Void)?
        var holdPlayback = false
        var stopCount = 0

        func voices() async -> [DesktopSpeechVoice] {
            [DesktopSpeechVoice(id: "com.apple.voice.zh", name: "Tingting", language: "zh-CN")]
        }

        func speak(
            _ request: DesktopSpeechRequest,
            completion: @escaping @MainActor @Sendable (UUID, DesktopSpeechCompletion) -> Void
        ) throws {
            requests.append(request)
            if holdPlayback {
                heldCompletion = { completion(request.id, .finished) }
                return
            }
            Task { @MainActor in
                completion(request.id, .finished)
            }
        }

        func stop() { stopCount += 1 }
    }

    final class StubCloudTTSSynthesizer: CloudTTSSynthesizing, @unchecked Sendable {
        private let lock = NSLock()
        private var shouldFail: Bool
        private var seenProfiles: [TtsEngineProfile] = []

        init(shouldFail: Bool = false) {
            self.shouldFail = shouldFail
        }

        func recordedProfiles() -> [TtsEngineProfile] { lock.withLock { seenProfiles } }

        func synthesize(
            text: String,
            profile: TtsEngineProfile,
            apiKey: String?,
            resolvedBaseUrl: String
        ) async throws -> CloudTTSAudioChunk {
            let fail = lock.withLock { () -> Bool in
                seenProfiles.append(profile)
                return shouldFail
            }
            if fail {
                throw CloudTTSError.httpError(statusCode: 503, message: "Service Unavailable")
            }
            return CloudTTSAudioChunk(data: Data([0x49, 0x44, 0x33, 0x03]), formatHint: "mp3")
        }
    }

    @MainActor
    final class StubPlaybackBackend: StreamingAudioPlaybackBackend {
        var playbackRate: Float = 1
        var isPaused = false
        func pause() { isPaused = true }
        func resume() -> Bool { isPaused = false; return true }

        var onFinishedChunk: (() -> Void)?
        var onOutputLevelChanged: ((Float) -> Void)?
        var playedChunks: [Data] = []
        var interruptFadeMs: [Int] = []

        func play(audioData: Data) throws {
            playedChunks.append(audioData)
            Task { @MainActor in
                self.onFinishedChunk?()
            }
        }

        func interrupt(fadeOutMs: Int) { interruptFadeMs.append(fadeOutMs) }
        func stopImmediately() { interrupt(fadeOutMs: 0) }
    }

    @MainActor
    struct StubPermissionChecker: DesktopVoiceCallPermissionChecking {
        let granted: Bool
        let message: String?
        let needsSettings: Bool

        func ensurePermissions(requireSpeechRecognition: Bool) async -> (granted: Bool, message: String?, needsSettings: Bool) {
            (granted, message, needsSettings)
        }

        func openSystemSettings() {}
    }

    @MainActor
    final class StubAudioPipeline: DesktopVoiceAudioPipelineControlling {
        var currentRoute: VoiceAudioRoute = .headphones
        var supportsAutomaticBargeIn: Bool = true
        var isMuted: Bool = false
        var onAudioBuffer: ((AVAudioPCMBuffer) -> Void)?
        var onInputLevelChanged: ((Float) -> Void)?
        var onSpeechActivityChanged: ((Bool) -> Void)?
        var onBargeInDetected: (() -> Void)?
        var onRouteChanged: ((VoiceAudioRoute) -> Void)?
        var onEngineRecovered: (() -> Void)?
        var onSessionInterrupted: ((Bool) -> Void)?
        var started = false

        func start() async throws { started = true }
        func stop() { started = false }
        func setMuted(_ muted: Bool) { isMuted = muted }
        func setAgentSpeaking(_ speaking: Bool, allowAutoBargeIn: Bool) {}
        func playReadyCue() {}
        func playSubtleThinkingCue() {}
    }

    @MainActor
    final class StubASRService: VoiceASRServiceProtocol {
        var onPartialTranscript: ((String) -> Void)?
        var onFinalTranscript: ((String) -> Void)?
        var onError: ((String) -> Void)?
        var isListening = false

        func startListening(languageCode: String) { isListening = true }
        func appendAudioBuffer(_ buffer: AVAudioPCMBuffer) {}
        func notifySpeechActivity(_ isSpeaking: Bool) {}
        func commitNow() {}
        func stopListening() { isListening = false }
    }

    @MainActor
    final class StubCascadedTransport: VoiceCallTransport {
        let transportName = "stub-cascaded"
        var supportsTimedPrompt = true
        var handlesFullDuplexAudio = false
        var callbacks: VoiceCallTransportCallbacks?
        var submittedTexts: [String] = []
        var proactive: [String] = []
        var hasActiveDelegation = false
        func sendProactive(_ text: String) async throws { proactive.append(text) }
        var cancelCount = 0

        func attach(callbacks: VoiceCallTransportCallbacks) { self.callbacks = callbacks }
        func submitUserUtterance(_ text: String) async throws { submittedTexts.append(text) }
        func cancelCurrentTurn() { cancelCount += 1 }
        func stop() { callbacks = nil }
    }

    // MARK: - 1. Step 1 Wire Protocol: URL, Headers, Body, Empty Account ID Rejection

    func testCreateCallSendsChatGPTVoiceIDsWithoutAPIAliasing() async throws {
        let provider = StubCredentialProvider { _ in
            CodexRealtimeCredentials(accessToken: "stub", accountId: "test", providerId: "test")
        }
        let response = try XCTUnwrap(HTTPURLResponse(url: CodexRealtimeWireProtocol.makeCreateCallURL(),
            statusCode: 201, httpVersion: nil, headerFields: ["Location": "/realtime/calls/rtc_voice"]))
        let answer = Data("v=0\r\no=- 1 2 IN IP4 127.0.0.1\r\ns=-\r\nt=0 0\r\n".utf8)
        let voices: [CodexRealtimeVoice] = [.wutong, .yulan, .bubbie, .bailin, .tanyang]
        let http = StubHTTPTransport(responses: Array(repeating: (answer, response), count: voices.count))
        let client = CodexRealtimeSignalingClient(credentialProvider: provider, httpTransport: http, modelCache: .init())
        for voice in voices {
            _ = try await client.createCall(offerSDP: "v=0", voice: voice, instructions: "test")
        }
        let requests = await http.requests
        let sent = try requests.map { request in
            let body = try JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any]
            let session = try XCTUnwrap(body?["session"] as? [String: Any])
            XCTAssertEqual(session["model"] as? String, "gpt-live-1.2-codex")
            let audio = try XCTUnwrap(session["audio"] as? [String: [String: String]])
            return try XCTUnwrap(audio["output"]?["voice"])
        }
        XCTAssertEqual(sent, ["wutong", "yulan", "bubbie", "bailin", "tanyang"])
    }

    func testCreateCallNegotiatesAndCachesOnlyOnModelRejection() async throws {
        let credentials = CodexRealtimeCredentials(accessToken: "stub", accountId: "test", providerId: "test")
        let provider = StubCredentialProvider { _ in credentials }
        func response(_ code: Int, _ body: String) -> (Data, HTTPURLResponse) {
            (Data(body.utf8), HTTPURLResponse(url: CodexRealtimeWireProtocol.makeCreateCallURL(), statusCode: code,
                httpVersion: nil, headerFields: ["Location": "/realtime/calls/rtc_model"])!)
        }
        let ok = response(201, "v=0\r\no=- 1 2 IN IP4 127.0.0.1\r\ns=-\r\nt=0 0\r\n")
        let http = StubHTTPTransport(responses: [response(400, "Invalid MODEL"), response(404, "NOT_FOUND"), ok, ok])
        let cache = CodexRealtimeSignalingClient.ModelCache()
        for _ in 0..<2 {
            let client = CodexRealtimeSignalingClient(credentialProvider: provider, httpTransport: http, modelCache: cache)
            let result = try await client.createCall(offerSDP: "v=0", instructions: "test")
            XCTAssertEqual(result.model, "gpt-live-1.1-codex")
        }
        let requests = await http.requests
        let models = try requests.map { request in
            let body = try JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any]
            let session = try XCTUnwrap(body?["session"] as? [String: Any])
            XCTAssertNil(session["voice"])
            let audio = try XCTUnwrap(session["audio"] as? [String: [String: String]])
            XCTAssertEqual(audio["output"]?["voice"], "cove")
            XCTAssertNil(session["speech_eagerness"])
            return try XCTUnwrap(session["model"] as? String)
        }
        XCTAssertEqual(models, ["gpt-live-1.2-codex", "gpt-live-1.2", "gpt-live-1.1-codex", "gpt-live-1.1-codex"])
        let otherAccount = await cache.preferred(CodexRealtimeConstants.defaultCodexBaseURL, "other")
        let otherEndpoint = await cache.preferred(URL(string: "https://other.invalid")!, credentials.accountId)
        XCTAssertEqual(otherAccount, 0)
        XCTAssertEqual(otherEndpoint, 0)
        for code in [400, 404, 403, 429, 500] {
            let failure = response(code, code == 400 || code == 404 ? "invalid_request: bad SDP" : "unsupported model")
            let transport = StubHTTPTransport(responses: [failure, ok])
            let denied = CodexRealtimeSignalingClient(credentialProvider: provider, httpTransport: transport, modelCache: .init())
            do {
                _ = try await denied.createCall(offerSDP: "v=0", instructions: "test")
                XCTFail("Unexpected fallback on HTTP \(code)")
            } catch CodexRealtimeError.httpFailure(let status, _) {
                XCTAssertEqual(status, code)
            }
            let count = await transport.requests.count
            XCTAssertEqual(count, 1)
        }
    }

    func testCreateCallRequestMatchesExactCodexRealtimeV3WireProtocol() throws {
        let creds = CodexRealtimeCredentials(
            accessToken: "secret-oauth-token",
            accountId: "acct_macos_987",
            providerId: DesktopCodexVoiceAuthSlot.providerId
        )
        let sessionId = "11111111-2222-3333-4444-555555555555"
        let offerSDP = "v=0\r\no=- 1 2 IN IP4 127.0.0.1\r\ns=-\r\nt=0 0\r\n"
        let initialItems = [
            CodexRealtimeInitialItem(role: .user, text: "帮我看一下日程"),
            CodexRealtimeInitialItem(role: .assistant, text: "好的，我来看看。")
        ]

        let request = try CodexRealtimeWireProtocol.makeCreateCallRequest(
            offerSDP: offerSDP,
            voice: .juniper,
            instructions: "你是 Amber。",
            initialItems: initialItems,
            credentials: creds,
            sessionId: sessionId
        )

        XCTAssertEqual(request.httpMethod, "POST")
        let comps = try XCTUnwrap(URLComponents(url: try XCTUnwrap(request.url), resolvingAgainstBaseURL: false))
        XCTAssertEqual(comps.scheme, "https")
        XCTAssertEqual(comps.host, "chatgpt.com")
        XCTAssertEqual(comps.path, "/backend-api/codex/realtime/calls")
        let query = Dictionary(uniqueKeysWithValues: (comps.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        XCTAssertEqual(query["intent"], "quicksilver")
        XCTAssertEqual(query["architecture"], "avas")

        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer secret-oauth-token")
        XCTAssertEqual(request.value(forHTTPHeaderField: "ChatGPT-Account-Id"), "acct_macos_987")
        XCTAssertEqual(request.value(forHTTPHeaderField: "OpenAI-Alpha"), "quicksilver=v2")
        XCTAssertEqual(request.value(forHTTPHeaderField: "originator"), "codex_cli_rs")
        XCTAssertEqual(request.value(forHTTPHeaderField: "x-session-id"), sessionId)
        XCTAssertEqual(request.value(forHTTPHeaderField: "session-id"), sessionId)

        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(request.httpBody)) as? [String: Any])
        XCTAssertEqual(body["sdp"] as? String, offerSDP)
        let session = try XCTUnwrap(body["session"] as? [String: Any])
        XCTAssertEqual(session["model"] as? String, "gpt-live-1.2-codex")
        XCTAssertEqual(session["instructions"] as? String, "你是 Amber。")
        let audio = try XCTUnwrap(session["audio"] as? [String: [String: String]])
        XCTAssertEqual(audio, ["output": ["voice": "juniper"]])
        XCTAssertNil(session["voice"])
        let delegation = try XCTUnwrap(session["delegation"] as? [String: Any])
        XCTAssertEqual(delegation["type"] as? String, "client")
        XCTAssertEqual(delegation["ack_filler"] as? Bool, true)
        let items = try XCTUnwrap(session["initial_items"] as? [[String: Any]])
        XCTAssertEqual(items.count, 2)

        // When initialItems is empty, initial_items key must be omitted.
        let emptyItemsReq = try CodexRealtimeWireProtocol.makeCreateCallRequest(
            offerSDP: offerSDP,
            instructions: "你是 Amber。",
            initialItems: [],
            credentials: creds,
            sessionId: sessionId
        )
        let emptyBody = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(emptyItemsReq.httpBody)) as? [String: Any])
        let emptySession = try XCTUnwrap(emptyBody["session"] as? [String: Any])
        XCTAssertNil(emptySession["initial_items"])

        // Empty ChatGPT-Account-Id must be rejected strictly.
        let badCreds = CodexRealtimeCredentials(accessToken: "tok", accountId: "   ", providerId: "p")
        XCTAssertThrowsError(
            try CodexRealtimeWireProtocol.makeCreateCallRequest(
                offerSDP: offerSDP,
                instructions: "test",
                credentials: badCreds,
                sessionId: sessionId
            )
        ) { error in
            XCTAssertEqual(error as? CodexRealtimeError, .missingAccountId)
        }
    }

    // MARK: - 2. Answer SDP Unwrapping & RFC 4566 CRLF Normalization

    func testDecodeAnswerSDPUnwrapsRawJSONAndNormalizesCRLF() throws {
        let expected = "v=0\r\no=- 1 2 IN IP4 127.0.0.1\r\ns=-\r\nt=0 0\r\n"

        XCTAssertEqual(try CodexRealtimeWireProtocol.decodeAnswerSDP(from: Data(expected.utf8)), expected)
        XCTAssertEqual(
            try CodexRealtimeWireProtocol.decodeAnswerSDP(from: Data("\n  \nv=0\no=- 1 2 IN IP4 127.0.0.1\rs=-\nt=0 0".utf8)),
            expected
        )
        XCTAssertEqual(
            try CodexRealtimeWireProtocol.decodeAnswerSDP(from: Data(#"{"sdp":"v=0\no=- 1 2 IN IP4 127.0.0.1\ns=-\nt=0 0"}"#.utf8)),
            expected
        )
        XCTAssertEqual(
            try CodexRealtimeWireProtocol.decodeAnswerSDP(from: Data(#"{"answer":{"sdp":"v=0\r\no=- 1 2 IN IP4 127.0.0.1\r\ns=-\r\nt=0 0"}}"#.utf8)),
            expected
        )
        XCTAssertEqual(
            try CodexRealtimeWireProtocol.decodeAnswerSDP(from: Data(#"{"data":{"sdp":"v=0\r\no=- 1 2 IN IP4 127.0.0.1\r\ns=-\r\nt=0 0\r\n"}}"#.utf8)),
            expected
        )
        XCTAssertEqual(
            try CodexRealtimeWireProtocol.decodeAnswerSDP(from: Data(#""v=0\r\no=- 1 2 IN IP4 127.0.0.1\r\ns=-\r\nt=0 0""#.utf8)),
            expected
        )

        for invalid in ["", "  \r\n ", "v=00\r\n", #"{"sdp":"bad"}"#, #""bad""#, #"{"broken":"#] {
            XCTAssertThrowsError(try CodexRealtimeWireProtocol.decodeAnswerSDP(from: Data(invalid.utf8))) { err in
                XCTAssertEqual(err as? CodexRealtimeError, .invalidAnswerSDP)
            }
        }
    }

    // MARK: - 3. Location Header Extraction & Path Traversal Defense

    func testExtractCallIdValidatesRtcAndUuidAndBlocksPathTraversal() throws {
        XCTAssertEqual(
            try CodexRealtimeWireProtocol.extractCallId(fromLocationHeader: "https://chatgpt.com/backend-api/codex/realtime/calls/rtc_mac_001"),
            "rtc_mac_001"
        )
        XCTAssertEqual(
            try CodexRealtimeWireProtocol.extractCallId(fromLocationHeader: "/v1/realtime/calls/550e8400-e29b-41d4-a716-446655440000?a=1"),
            "550e8400-e29b-41d4-a716-446655440000"
        )

        for bad in [nil, "", "../rtc_123", "/calls/rtc_123/..", "/calls/%2e%2e/rtc_123", "/calls/rtc_123%2fadmin", "/calls/rtc_"] as [String?] {
            XCTAssertThrowsError(try CodexRealtimeWireProtocol.extractCallId(fromLocationHeader: bad))
        }
    }

    // MARK: - 4. Step 2 Sideband 404 Backoff [100, 300, 800] & Headers

    func testSideband404BackoffRetriesAndCarriesRequiredHeaders() async throws {
        let sleepRecorder = SleepRecorder()
        let ws = FakeWebSocketConnection()
        let connector = ScriptedWebSocketConnector(outcomes: [
            .failure(CodexRealtimeWebSocketConnectError.httpStatus(404, "Not Found")),
            .failure(CodexRealtimeWebSocketConnectError.httpStatus(404, "Not Found")),
            .success(ws)
        ])
        let creds = CodexRealtimeCredentials(accessToken: "tok_ws", accountId: "acct_ws", providerId: DesktopCodexVoiceAuthSlot.providerId)
        let client = CodexRealtimeSignalingClient(
            credentialProvider: StubCredentialProvider(result: .success(creds)),
            httpTransport: StubHTTPTransport(responses: []),
            webSocketConnector: connector,
            retryDelaysMs: [100, 300, 800],
            sleepFn: { ms in await sleepRecorder.record(ms) }
        )

        try await client.attachSideband(
            callId: "rtc_ws_001",
            sessionId: "sess-mac-1",
            credentials: creds,
            onEvent: { _ in },
            onDisconnect: { _ in }
        )

        let sleeps = await sleepRecorder.recorded()
        XCTAssertEqual(sleeps, [100, 300])
        let reqs = await connector.capturedRequests()
        XCTAssertEqual(reqs.count, 3)
        XCTAssertEqual(reqs.first?.url?.absoluteString, "wss://api.openai.com/v1/live/rtc_ws_001")
        XCTAssertEqual(reqs.first?.value(forHTTPHeaderField: "Authorization"), "Bearer tok_ws")
        XCTAssertEqual(reqs.first?.value(forHTTPHeaderField: "ChatGPT-Account-Id"), "acct_ws")
        XCTAssertEqual(reqs.first?.value(forHTTPHeaderField: "OpenAI-Alpha"), "quicksilver=v2")
        XCTAssertEqual(reqs.first?.value(forHTTPHeaderField: "originator"), "codex_cli_rs")
        XCTAssertEqual(reqs.first?.value(forHTTPHeaderField: "x-session-id"), "sess-mac-1")
        XCTAssertEqual(reqs.first?.value(forHTTPHeaderField: "session-id"), "sess-mac-1")

        await client.closeGracefully()
        XCTAssertEqual(ws.recordedSent().last, #"{"type":"session.close"}"#)
    }

    // MARK: - 5. Step 3 Frameless Bidi 7 Events & 500-Byte UTF-8 Character-Boundary Chunking

    func testParseAllSevenFramelessBidiEventsAndChunkUTF8SafelyAt500Bytes() {
        XCTAssertEqual(
            CodexRealtimeWireProtocol.parseServerEvent(from: #"{"type":"session.started","session":{"id":"s1"}}"#),
            .sessionStarted(sessionId: "s1")
        )
        XCTAssertEqual(
            CodexRealtimeWireProtocol.parseServerEvent(from: #"{"type":"session.updated","session":{"id":"s1"}}"#),
            .sessionUpdated(sessionId: "s1")
        )
        XCTAssertEqual(
            CodexRealtimeWireProtocol.parseServerEvent(from: #"{"type":"input_transcript.added","item":{"id":"u1","text":"查一下明天天气"}}"#),
            .inputTranscriptAdded(itemId: "u1", text: "查一下明天天气")
        )
        XCTAssertEqual(
            CodexRealtimeWireProtocol.parseServerEvent(from: #"{"type":"output_transcript.added","item":{"id":"a1","text":"好的，正在查"}}"#),
            .outputTranscriptAdded(itemId: "a1", text: "好的，正在查")
        )
        XCTAssertEqual(
            CodexRealtimeWireProtocol.parseServerEvent(from: #"{"type":"turn.done","turn":{"id":"t1","role":"user","transcript":"查天气"}}"#),
            .turnDone(role: .user, transcript: "查天气", itemId: "t1")
        )
        XCTAssertEqual(
            CodexRealtimeWireProtocol.parseServerEvent(from: #"{"type":"delegation.created","item":{"id":"del_1","type":"delegation","target":"client","content":[{"type":"text","text":"查北京天气"}]}}"#),
            .delegationCreated(itemId: "del_1", target: "client", prompt: "查北京天气")
        )
        XCTAssertEqual(
            CodexRealtimeWireProtocol.parseServerEvent(from: #"{"type":"error","error":{"code":"rate_limit","message":"请求过多"}}"#),
            .error(code: "rate_limit", message: "请求过多")
        )

        // 500-byte UTF-8 safe chunking with 3-byte Chinese chars and 4-byte emoji (👨‍👩‍👧‍👦).
        let longText = String(repeating: "北京天气晴朗👨‍👩‍👧‍👦，温度二十二度。", count: 40)
        let chunks = CodexRealtimeTextChunker.chunkUTF8(longText, maxBytes: 500)
        XCTAssertGreaterThan(chunks.count, 1)
        for chunk in chunks {
            XCTAssertLessThanOrEqual(chunk.utf8.count, 500)
            XCTAssertFalse(chunk.isEmpty)
        }
        XCTAssertEqual(chunks.joined(), longText)
    }

    // MARK: - 6. Direct WebRTC Retry (VPN Bypass) & Delegation Loop

    func testRealtimeTransportRetriesDirectWebRTCAndExecutesDelegationLoop() async throws {
        let creds = CodexRealtimeCredentials(accessToken: "tok_rt", accountId: "acct_rt", providerId: DesktopCodexVoiceAuthSlot.providerId)
        let okResponse = HTTPURLResponse(
            url: CodexRealtimeWireProtocol.makeCreateCallURL(),
            statusCode: 201,
            httpVersion: "HTTP/1.1",
            headerFields: ["Location": "https://chatgpt.com/backend-api/codex/realtime/calls/rtc_loop_01"]
        )!
        let answerBody = #"{"sdp":"v=0\no=- 10 2 IN IP4 127.0.0.1\ns=-\nt=0 0"}"#
        let ws = FakeWebSocketConnection()
        let client = CodexRealtimeSignalingClient(
            credentialProvider: StubCredentialProvider(result: .success(creds)),
            httpTransport: StubHTTPTransport(responses: [(Data(answerBody.utf8), okResponse)]),
            webSocketConnector: ScriptedWebSocketConnector(outcomes: [.success(ws)]),
            retryDelaysMs: [10]
        )

        let peer = StubPeerEngine()
        peer.failFirstNonDirect = true
        let delegation = StubDelegationExecutor()
        delegation.resultText = String(repeating: "已完成本地日程查询并整理结果。", count: 30)

        let transport = DesktopCodexRealtimeVoiceTransport(
            signalingClient: client,
            peerEngine: peer,
            delegationExecutor: delegation,
            instructions: "测试"
        )
        var statusUpdates: [(String?, Bool)] = []
        transport.attach(callbacks: VoiceCallTransportCallbacks(
            onAssistantTextDelta: { _ in },
            onAssistantTurnCompleted: {},
            onAssistantTurnFailed: { _ in },
            onStatusChanged: { line, acting in statusUpdates.append((line, acting)) }
        ))

        try await transport.start()
        XCTAssertEqual(peer.connectCalls, [false, true], "Should retry once with direct=true after WebRTC failure")

        // Push delegation.created from server and wait deterministically for chunked delegation.context.append frames.
        ws.pushIncoming(#"{"type":"delegation.created","item":{"id":"del_99","type":"delegation","target":"client","content":[{"type":"text","text":"查一下我明天的日程"}]}}"#)
        for _ in 0..<50 {
            if ws.recordedSent().count >= 2 { break }
            try await Task.sleep(for: .milliseconds(20))
        }

        XCTAssertEqual(delegation.receivedPrompts, ["查一下我明天的日程"])
        let sent = ws.recordedSent()
        XCTAssertGreaterThan(sent.count, 1, "Long Chinese delegation output must be split into multiple 500B chunks")
        var reassembled = ""
        for payload in sent {
            let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any])
            XCTAssertEqual(obj["type"] as? String, "delegation.context.append")
            XCTAssertEqual(obj["delegation_item_id"] as? String, "del_99")
            XCTAssertNil(obj["text"])
            let content = try XCTUnwrap(obj["content"] as? [[String: Any]])
            XCTAssertEqual(content.count, 1)
            XCTAssertEqual(content.first?["type"] as? String, "input_text")
            let chunkText = try XCTUnwrap(content.first?["text"] as? String)
            XCTAssertLessThanOrEqual(chunkText.utf8.count, 500)
            reassembled += chunkText
        }
        XCTAssertEqual(reassembled, delegation.resultText)

        let sessionPayloads = CodexRealtimeWireProtocol.makeSessionContextAppendPayloads(
            text: "补充一条 macOS 上下文",
            channel: .commentary
        )
        XCTAssertEqual(sessionPayloads.count, 1)
        let sessionObj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(sessionPayloads[0].utf8)) as? [String: Any])
        XCTAssertEqual(sessionObj["type"] as? String, "session.context.append")
        XCTAssertEqual(sessionObj["channel"] as? String, "commentary")
        XCTAssertNil(sessionObj["text"])
        let sessionContent = try XCTUnwrap(sessionObj["content"] as? [[String: Any]])
        XCTAssertEqual(sessionContent.first?["type"] as? String, "input_text")
        XCTAssertEqual(sessionContent.first?["text"] as? String, "补充一条 macOS 上下文")

        transport.stop()
    }

    // MARK: - 7. Standalone Voice Auth Slot Isolation & SIWC Distinction

    func testStandaloneCodexVoiceSlotIsolatedFromSIWCChatProvider() throws {
        XCTAssertEqual(DesktopVoiceCallEngineMode.codexRealtime.title, "ChatGPT 极速语音")
        XCTAssertEqual(DesktopCodexVoiceAuthSlot.providerId, "__amber_codex_voice__")

        let siwcID = UUID()
        let siwcProvider = DesktopProviderConfiguration(
            id: siwcID,
            name: "OpenAI SIWC",
            kind: .responses,
            baseURL: DesktopChatGPTSIWCConstants.apiBaseURL,
            models: [DesktopModelConfiguration(modelID: "gpt-5")],
            authMode: .chatgptSiwc
        )
        let siwcCreds = DesktopSIWCCredentials(
            accessToken: "siwc_tok",
            refreshToken: "siwc_ref",
            idToken: nil,
            clientId: "client_1",
            extAgentHostId: "urn:uuid:11111111-1111-1111-1111-111111111111",
            expiresAtMillis: 9_999_999_999_999,
            earliestRefreshAtMillis: 0,
            scopes: DesktopChatGPTSIWCConstants.scopes,
            subject: "sub-1",
            email: "siwc-user@example.com",
            name: "SIWC User",
            planType: "plus",
            pendingVerificationAtMillis: nil
        )

        // Case A: SIWC signed in, no Codex voice slot -> SIWC email detected, Codex voice nil.
        let settingsNoCodex = makeSettings(
            siwcCreds: [siwcID.uuidString.lowercased(): siwcCreds]
        )
        try settingsNoCodex.saveProvider(siwcProvider, apiKey: "")
        XCTAssertNil(settingsNoCodex.signedInCodexVoiceAccount())
        XCTAssertEqual(settingsNoCodex.signedInChatGptSiwcEmail(), "siwc-user@example.com")

        // Case B: Standalone __amber_codex_voice__ slot signed in alongside SIWC -> both coexist cleanly.
        let voiceTokens = IOSCodexAuthTokens(
            accessToken: "codex_voice_tok",
            refreshToken: "codex_voice_ref",
            expiresAtMillis: 9_999_999_999_999,
            accountId: "acct_voice_only",
            email: "voice@example.com",
            planType: "pro",
            idToken: nil
        )
        let settingsWithVoiceSlot = makeSettings(
            codexTokens: [DesktopCodexVoiceAuthSlot.providerId: voiceTokens],
            siwcCreds: [siwcID.uuidString.lowercased(): siwcCreds]
        )
        try settingsWithVoiceSlot.saveProvider(siwcProvider, apiKey: "")
        let voiceAccount = try XCTUnwrap(settingsWithVoiceSlot.signedInCodexVoiceAccount())
        XCTAssertEqual(voiceAccount.providerId, DesktopCodexVoiceAuthSlot.providerId)
        XCTAssertEqual(voiceAccount.accountId, "acct_voice_only")
        XCTAssertEqual(voiceAccount.displayLabel, "voice@example.com · pro")
        XCTAssertEqual(settingsWithVoiceSlot.signedInChatGptSiwcEmail(), "siwc-user@example.com")
    }

    // MARK: - 8. Phase 1 Unified Streaming TTS + Keychain Isolation + Automatic Fallback

    func testManualTTSKeyCannotFollowAnEditedProfileToAnotherService() throws {
        let settings = makeSettings()
        var profile = TtsEngineProfile(
            id: "voice", name: "朗读", provider: .openaiCompatible, baseUrl: "https://first.invalid/v1",
            apiKeyRef: nil, linkedChatProviderId: nil, groupId: nil, model: "tts", voiceId: "voice",
            speed: 1, instructions: "", streaming: true)
        profile = try XCTUnwrap(settings.upsertTtsProfile(profile, apiKey: "tts-first", activate: true))
        profile.speed = 1.3
        let sameService = try XCTUnwrap(settings.upsertTtsProfile(profile, apiKey: nil))
        XCTAssertEqual(settings.resolvedTtsApiKey(for: sameService), "tts-first")

        profile.baseUrl = "https://second.invalid/v1"
        XCTAssertNil(settings.resolvedTtsApiKey(for: profile))
        XCTAssertNil(settings.upsertTtsProfile(profile, apiKey: " "))
        profile.apiKeyRef = nil
        XCTAssertNil(settings.resolvedTtsApiKey(for: profile))
        XCTAssertNil(settings.upsertTtsProfile(profile, apiKey: nil))
        XCTAssertEqual(settings.activeTtsProfile(), sameService)
        let changed = try XCTUnwrap(settings.upsertTtsProfile(profile, apiKey: "tts-second"))
        XCTAssertEqual(settings.resolvedTtsApiKey(for: changed), "tts-second")
        XCTAssertNil(settings.resolvedTtsApiKey(for: sameService))
    }

    func testManualWhisperAddressEditDropsOnlyTheOldAuthorizationAcrossRelaunch() {
        let suite = "amber.mac.voice.whisper.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let secrets = DesktopMemoryVoiceSecretStore()
        let settings = makeSettings(defaults: defaults, voiceSecrets: secrets)
        settings.voiceSettings.cloudAsrBaseUrl = "https://first.invalid/v1"
        settings.setCloudAsrApiKey("asr-first")
        settings.voiceSettings.cloudAsrModel = "whisper-test"
        XCTAssertEqual(settings.resolvedCloudAsrConfiguration().apiKey, "asr-first")
        settings.voiceSettings.cloudAsrBaseUrl = "https://second.invalid/v1"
        XCTAssertNil(settings.resolvedCloudAsrConfiguration().apiKey)
        let reopened = makeSettings(defaults: defaults, voiceSecrets: secrets)
        XCTAssertNil(reopened.resolvedCloudAsrConfiguration().apiKey)
        XCTAssertEqual(reopened.resolvedCloudAsrConfiguration().baseUrl, "https://second.invalid/v1")
        reopened.setCloudAsrApiKey("asr-second")
        XCTAssertEqual(reopened.resolvedCloudAsrConfiguration().apiKey, "asr-second")
    }

    func testCloudTTSProfileUsesKeychainOnlyAndFallsBackToSystemOnCloudError() async throws {
        let suiteName = "amber.mac.voice.tts.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        let voiceSecrets = DesktopMemoryVoiceSecretStore()
        let settings = makeSettings(defaults: defaults, voiceSecrets: voiceSecrets)

        var profile = TtsEngineProfile(
            id: "cloud-minimax-tts",
            name: "MiniMax 自定义声音",
            provider: .minimax,
            baseUrl: TtsProviderKind.minimax.defaultBaseUrl,
            apiKeyRef: nil,
            linkedChatProviderId: nil,
            groupId: nil,
            model: TtsProviderKind.minimax.defaultModel,
            voiceId: "custom-clone-id",
            speed: 1.0,
            instructions: "",
            streaming: true
        )
        let utterance = "恁搁那儿弄啥嘞？"
        let legacyProfile = try JSONDecoder().decode(TtsEngineProfile.self, from: JSONEncoder().encode(profile))
        XCTAssertNil(legacyProfile.miniMaxPronunciationRules)
        XCTAssertNil(CloudTTSClient.miniMaxRequestBody(text: utterance, profile: legacyProfile)["pronunciation_dict"])

        let pronunciationRules = ["啥嘞/(sha4)(lei5)"]
        profile.miniMaxPronunciationRules = pronunciationRules
        let saved = settings.upsertTtsProfile(profile, apiKey: "sk-super-secret-tts-key", activate: true)
        XCTAssertNotNil(saved)
        XCTAssertEqual(settings.activeTtsProfile().id, profile.id)
        XCTAssertEqual(settings.resolvedTtsApiKey(for: try XCTUnwrap(saved)), "sk-super-secret-tts-key")
        settings.speechRate = 0.35
        settings.setTtsProfileSpeed(id: profile.id, speed: 1.4)
        XCTAssertEqual(settings.speechRate, 0.35)
        let reopened = makeSettings(defaults: defaults, voiceSecrets: voiceSecrets)
        XCTAssertEqual(reopened.activeTtsProfile().speed, 1.4)
        XCTAssertEqual(reopened.activeTtsProfile().miniMaxPronunciationRules, pronunciationRules)
        let requestBody = CloudTTSClient.miniMaxRequestBody(text: utterance, profile: reopened.activeTtsProfile())
        let pronunciationDict = requestBody["pronunciation_dict"] as? [String: [String]]
        XCTAssertEqual(pronunciationDict?["tone"], pronunciationRules)
        XCTAssertEqual(requestBody["text"] as? String, utterance)

        // Verify raw API key NEVER leaks into UserDefaults.
        let storedBlob = defaults.data(forKey: DesktopSettings.voiceSettingsDefaultsKey)
        let blobString = storedBlob.flatMap { String(data: $0, encoding: .utf8) } ?? ""
        XCTAssertFalse(blobString.contains("sk-super-secret-tts-key"))

        // Verify cloud failure falls back transparently to system speech backend.
        let systemBackend = StubSpeechBackend()
        let failingSynth = StubCloudTTSSynthesizer(shouldFail: true)
        let playbackBackend = StubPlaybackBackend()
        let cloudPlayer = StreamingAudioPlayer(synthesizer: failingSynth, backend: playbackBackend, maxPrefetch: 2)
        let player = DesktopSpeechPlayer(settings: reopened, backend: systemBackend, cloudPlayer: cloudPlayer)

        XCTAssertTrue(player.speak(text: "你好世界。这是第二句测试。", messageID: UUID()))
        for _ in 0..<50 {
            if !systemBackend.requests.isEmpty && player.fallbackNotice != nil { break }
            try await Task.sleep(for: .milliseconds(20))
        }

        let synthesized = try XCTUnwrap(failingSynth.recordedProfiles().first)
        XCTAssertEqual(synthesized.voiceId, profile.voiceId)
        XCTAssertEqual(synthesized.speed, 1.4)
        XCTAssertFalse(systemBackend.requests.isEmpty, "Cloud TTS error must fall back to system speech backend")
        XCTAssertNotNil(player.fallbackNotice)
    }

    @MainActor
    final class StubTextProvider: DesktopTextProvider {
        var completesImmediately = true
        var response: String?
        var requests: [DesktopProviderConfiguration] = []
        func start(
            configuration: DesktopProviderConfiguration,
            apiKey: String,
            messages: [DesktopMessage],
            responseID: UUID
        ) throws -> DesktopGeneration {
            let gen = DesktopGeneration()
            requests.append(configuration)
            if let response { gen.yield(.snapshot(text: response, reasoning: "")) }
            if completesImmediately { gen.yield(.complete) }
            return gen
        }
    }

    // MARK: - 9. Phase 2 Voice Call State Machine, Stop vs Backchannel, Spoken Prompt Injection

    func testVoiceCallPausesPlayingClipAndBlocksPlaybackDuringListening() async throws {
        let settings = makeSettings()
        let conversation = DesktopConversation()
        let workspace = DesktopWorkspace(settings: settings, storage: DesktopMemoryConversationStorage([conversation]),
                                         provider: StubTextProvider(), initialConversations: [conversation])
        let session = DesktopVoiceCallSession(
            permissionChecker: StubPermissionChecker(granted: true, message: nil, needsSettings: false),
            audioPipeline: StubAudioPipeline(), speechPlayer: DesktopSpeechPlayer(settings: settings, backend: StubSpeechBackend()),
            asrFactory: { _ in StubASRService() }, transportFactory: { StubCascadedTransport() })
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).wav")
        let player = DesktopAudioPlayerController()
        defer {
            player.stopAndCleanup()
            session.endCall()
            try? FileManager.default.removeItem(at: url)
        }
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 32000))
        buffer.frameLength = 32000
        buffer.floatChannelData?[0].update(repeating: 0, count: 32000)
        try AVAudioFile(forWriting: url, settings: format.settings).write(from: buffer)
        player.toggle(urlString: url.absoluteString)
        XCTAssertTrue(player.isPlaying)
        await session.startCall(workspace: workspace)
        XCTAssertEqual(session.phase, .listening)
        XCTAssertTrue(VoiceCallRuntimeRegistry.shared.hasActiveCall)
        XCTAssertFalse(player.isPlaying)
        player.toggle(urlString: url.absoluteString)
        XCTAssertFalse(player.isPlaying)
        session.endCall()
        player.toggle(urlString: url.absoluteString)
        XCTAssertTrue(player.isPlaying)
    }

    func testVoiceCallStateMachineDistinguishesStopVsBackchannelAndScopesSpokenPrompt() async throws {
        let settings = makeSettings()
        let conversation = DesktopConversation(title: "语音测试")
        let workspace = DesktopWorkspace(
            settings: settings,
            storage: DesktopMemoryConversationStorage([conversation]),
            provider: StubTextProvider(),
            initialConversations: [conversation]
        )
        let convID = try XCTUnwrap(workspace.selectedID)

        let systemBackend = StubSpeechBackend()
        let speech = DesktopSpeechPlayer(settings: settings, backend: systemBackend)
        let pipeline = StubAudioPipeline()
        let asr = StubASRService()
        let transport = StubCascadedTransport()
        let session = DesktopVoiceCallSession(
            permissionChecker: StubPermissionChecker(granted: true, message: nil, needsSettings: false),
            audioPipeline: pipeline,
            speechPlayer: speech,
            asrFactory: { _ in asr },
            transportFactory: { transport }
        )

        // Before call starts: spoken prompt must NOT be injected in system or Layer 5 user envelope.
        let beforeMessages = try workspace.requestMessages(
            [DesktopMessage(role: .user, text: "你好")],
            conversationID: convID,
            configuration: try XCTUnwrap(settings.selectedProvider)
        )
        XCTAssertFalse(beforeMessages.contains { $0.text.contains(VoiceCallPromptPolicy.spokenStylePrompt) })

        await session.startCall(workspace: workspace)
        XCTAssertEqual(session.phase, .listening)
        XCTAssertTrue(pipeline.started)

        // During active call: spoken prompt IS injected in Layer 5 user envelope while static system prefix stays byte-identical.
        let duringMessages = try workspace.requestMessages(
            [DesktopMessage(role: .user, text: "你好")],
            conversationID: convID,
            configuration: try XCTUnwrap(settings.selectedProvider)
        )
        XCTAssertEqual(duringMessages.first?.text, beforeMessages.first?.text)
        XCTAssertFalse(duringMessages.first?.text.contains(VoiceCallPromptPolicy.spokenStylePrompt) ?? false)
        XCTAssertTrue(duringMessages.last(where: { $0.role == .user })?.text.contains(VoiceCallPromptPolicy.spokenStylePrompt) ?? false)

        // User speaks -> thinking -> acting -> speaking.
        session.handleCommittedUserTranscript("帮我查一下今天日程")
        XCTAssertEqual(session.phase, .thinking)
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(transport.submittedTexts, ["帮我查一下今天日程"])

        transport.callbacks?.onStatusChanged("正在调用 calendar_list…", true)
        XCTAssertEqual(session.phase, .acting)

        transport.callbacks?.onAssistantTextDelta("今天下午三点有一个产品评审会。")
        XCTAssertEqual(session.phase, .speaking)

        // Lightweight backchannel ("嗯" / "好的") during speaking must NOT cancel turn or submit new turn.
        session.handleCommittedUserTranscript("嗯")
        XCTAssertEqual(transport.cancelCount, 0)
        XCTAssertEqual(transport.submittedTexts.count, 1)
        XCTAssertEqual(session.phase, .speaking)

        // Explicit stop command ("停" / "别说了") immediately aborts without submitting a new turn.
        session.handleCommittedUserTranscript("别说了")
        XCTAssertEqual(transport.cancelCount, 1)
        XCTAssertEqual(transport.submittedTexts.count, 1)
        XCTAssertEqual(session.phase, .listening)

        // Hang up -> revokes spoken prompt and stops pipeline.
        session.endCall()
        XCTAssertFalse(pipeline.started)
        let afterMessages = try workspace.requestMessages(
            [DesktopMessage(role: .user, text: "你好")],
            conversationID: convID,
            configuration: try XCTUnwrap(settings.selectedProvider)
        )
        XCTAssertEqual(afterMessages.first?.text, beforeMessages.first?.text)
        XCTAssertFalse(afterMessages.contains { $0.text.contains(VoiceCallPromptPolicy.spokenStylePrompt) })
    }

    func testDesktopLiveRoutingAndWorkspacePreflight() async throws {
        let settings = makeSettings()
        let owner = DesktopConversation()
        let session = DesktopVoiceCallSession(
            permissionChecker: StubPermissionChecker(granted: false, message: "permission", needsSettings: true),
            audioPipeline: StubAudioPipeline())
        let workspace = DesktopWorkspace(settings: settings, storage: DesktopMemoryConversationStorage([owner]),
            provider: StubTextProvider(), initialConversations: [owner], voiceCall: session)
        settings.voiceSettings.callEngineMode = .dashscopeRealtime
        settings.voiceSettings.dashScopeVoice.model = DashScopeVoiceOptions.liveModel
        try settings.saveDashScopeRealtime(apiKey: "test")
        await session.startCall(workspace: workspace)
        XCTAssertTrue(session.errorMessage?.contains("工作空间 ID") == true)
        XCTAssertFalse(session.requiresSettingsRedirect)
        let config = try XCTUnwrap(settings.resolvedDashScopeRealtime())
        func route() throws -> GeminiLiveVoiceTransport {
            let transport = try session.makeRealtimeTransport(workspace: workspace, preferences: settings.voiceSettings, soul: nil)
            return try XCTUnwrap(transport as? GeminiLiveVoiceTransport)
        }
        settings.voiceSettings.dashScopeVoice.workspaceID = "ws-test"
        settings.voiceSettings.dashScopeVoice.region = .singapore
        let live = try route()
        XCTAssertTrue(live.usesOverlappingSpeech)
        XCTAssertEqual(live.socketURL(config)?.host, "ws-test.ap-southeast-1.maas.aliyuncs.com")
        XCTAssertEqual(live.socketURL(config)?.path, "/api-ws/v1/live")
        XCTAssertEqual(settings.voiceSettings.dashScopeVoice.effectiveVoice, "yunshu")
        for model in DashScopeVoiceOptions.models where model != DashScopeVoiceOptions.liveModel {
            settings.voiceSettings.dashScopeVoice.model = model
            XCTAssertEqual(settings.voiceSettings.dashScopeVoice.voice, settings.voiceSettings.dashScopeVoice.defaultVoice)
            let realtime = try route()
            XCTAssertFalse(realtime.usesOverlappingSpeech)
            XCTAssertEqual(realtime.socketURL(config)?.path, "/api-ws/v1/realtime")
        }
        settings.voiceSettings.dashScopeVoice.voice = "replica-123"
        settings.voiceSettings.dashScopeVoice.model = DashScopeVoiceOptions.liveModel
        XCTAssertEqual(settings.voiceSettings.dashScopeVoice.effectiveVoice, "replica-123")
        settings.voiceSettings.callEngineMode = .geminiLive
        XCTAssertThrowsError(try route())
        try settings.saveGeminiLiveConfiguration(apiKey: "fixture")
        XCTAssertEqual(try route().transportName, "gemini-live-websocket")
        settings.voiceSettings.geminiLiveModel = .duplex
        XCTAssertEqual(try route().transportName, "gemini-live-duplex")
    }

    @MainActor private final class DuplexSocket: GeminiLiveWebSocketTransporting {
        var onMessage: ((Data) -> Void)?
        var onClosed: ((String, Bool) -> Void)?
        var connected = false
        var upgradeStatus: Int?
        var handshake = "interaction.connected"
        func connect(url: URL, headers: [String: String]) async throws { connected = true }
        func send(jsonObject: [String: Any]) async throws {
            if jsonObject["event_type"] as? String == "interaction.connect" {
                if let upgradeStatus {
                    onClosed?("HTTP \(upgradeStatus)", false)
                } else {
                    emit(["event_type": handshake])
                }
            }
        }
        func emit(_ event: [String: Any]) { onMessage?(try! JSONSerialization.data(withJSONObject: event)) }
        func close() { connected = false }
    }

    @MainActor private final class DuplexAudio: GeminiLiveAudioEngine {
        var onMicPCM16kChunk: ((Data, Float) -> Void)?
        var onOutputLevelChanged: ((Float) -> Void)?
        var onRouteChanged: ((VoiceAudioRoute) -> Void)?
        var onAudioInterruptionChanged: ((Bool) -> Void)?
        var onRecoveryFailed: (() -> Void)?
        var starts = 0
        var flushes = 0
        func start() throws { starts += 1 }
        func stop() {}
        var onPlaybackProgress: ((Int, Int) -> Void)?
        var queued = 0
        var played = 0
        func enqueuePCM24k(_ pcmData: Data) {
            queued += pcmData.count / 2
            onPlaybackProgress?(played, queued)
        }
        func drain() {
            played += queued
            queued = 0
            onPlaybackProgress?(played, queued)
        }
        func flushPlayback() { flushes += 1 }
        func setInputMuted(_ muted: Bool) {}
        func setRemoteVolume(_ value: Double) {}
        func toggleSpeakerRoute() {}
        func currentAudioRoute() -> VoiceAudioRoute { .speaker }
    }

    func testDesktopDuplexCaptionsChatAndReconnect() async throws {
        let settings = makeSettings(), owner = DesktopConversation()
        settings.voiceSettings.callEngineMode = .geminiLive
        settings.voiceSettings.geminiLiveModel = .duplex
        let audio = DuplexAudio()
        var sockets: [DuplexSocket] = []
        let transport = GeminiLiveVoiceTransport(configurationProvider: {
            .init(providerId: "test", providerName: "test", apiKey: "private-key", baseUrl: "https://relay.test")
        }, delegationExecutor: StubDelegationExecutor(), model: .duplex, createInteraction: { _ in "id" },
           instructions: "Amber", webSocketFactory: {
               let socket = DuplexSocket()
               sockets.append(socket)
               return socket
           }, audioEngine: audio)
        let session = DesktopVoiceCallSession(
            permissionChecker: StubPermissionChecker(granted: true, message: nil, needsSettings: false),
            audioPipeline: StubAudioPipeline(), transportFactory: { transport })
        let workspace = DesktopWorkspace(settings: settings, storage: DesktopMemoryConversationStorage([owner]),
            provider: StubTextProvider(), initialConversations: [owner], voiceCall: session)
        await session.startCall(workspace: workspace)
        defer { session.endCall() }
        let socket = try XCTUnwrap(sockets.first)
        XCTAssertEqual(audio.starts, 1)
        XCTAssertFalse(session.sendCallText("文字"))
        XCTAssertTrue(session.fallbackNotice?.contains("仅支持语音") == true)
        XCTAssertTrue(workspace.conversations[0].messages.isEmpty)
        for id in ["a", "b"] {
            socket.emit(["event_type": "output.transcript.start", "source": "user", "transcript_id": id])
            socket.emit(["event_type": "output.transcript.delta", "text": id, "transcript_id": id])
        }
        socket.emit(["event_type": "output.transcript.delta", "text": "1", "transcript_id": "a"])
        socket.emit(["event_type": "output.transcript.stop", "transcript_id": "a"])
        XCTAssertEqual(session.liveUserTranscript, "b")
        socket.emit(["event_type": "output.transcript.stop", "transcript_id": "b"])
        XCTAssertEqual(workspace.conversations[0].messages.map(\.text), ["a1", "b"])
        XCTAssertEqual(audio.flushes, 0)
        let receipt = CrossDeviceReply(key: "duplex", conversationId: owner.id.uuidString, source: "手机", body: "完成")
        XCTAssertFalse(session.receiveDeviceReply(receipt))
        session.pollProactiveVoice()
        socket.emit(["event_type": "function_call", "call_id": "send", "name": "send_to_chat",
                     "arguments": ["content": "备忘"]])
        for _ in 0..<30 where workspace.conversations[0].messages.count < 3 {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(workspace.conversations[0].messages.last?.text, "备忘")
        XCTAssertFalse(workspace.conversations[0].messages.last?.isVoiceCallTranscript == true)
        workspace.appendRealtimeVoiceTranscriptMessage(role: .user, text: "--- 月色.md ---\n正文\n---", in: owner.id)
        socket.emit(["event_type": "output.transcript.start", "source": "user", "transcript_id": "reading"])
        socket.emit(["event_type": "output.transcript.stop", "transcript_id": "reading", "text": "念一下我刚发的小说"])
        XCTAssertTrue(session.fallbackNotice?.contains("文件伴读") == true)
        XCTAssertEqual(session.reading.state, .idle)
        socket.emit(["event_type": "media.standby"])
        XCTAssertNotNil(session.activeStatusLine)
        socket.onClosed?("network", true)
        XCTAssertEqual(session.phase, .reconnecting)
        XCTAssertNil(session.activeStatusLine)
        for _ in 0..<50 where audio.starts < 2 { try await Task.sleep(for: .milliseconds(30)) }
        XCTAssertEqual(audio.starts, 2)
        XCTAssertEqual(session.phase, .listening)
        sockets.last?.onClosed?("denied private-key", false)
        XCTAssertFalse(session.isActive)
        XCTAssertFalse(session.errorMessage?.contains("private-key") == true)
    }

    func testDuplexDisconnectDuringFarewellDrainsQueuedAndUnscheduledSamples() async throws {
        let owner = DesktopConversation(), settings = makeSettings()
        settings.voiceSettings.callEngineMode = .geminiLive
        let audio = DuplexAudio(), socket = DuplexSocket()
        let transport = GeminiLiveVoiceTransport(configurationProvider: {
            .init(providerId: "test", providerName: "test", apiKey: "fixture", baseUrl: "https://relay.test")
        }, delegationExecutor: StubDelegationExecutor(), model: .duplex, createInteraction: { _ in "id" },
           instructions: "Amber", webSocketFactory: { socket }, audioEngine: audio)
        let session = DesktopVoiceCallSession(
            permissionChecker: StubPermissionChecker(granted: true, message: nil, needsSettings: false),
            audioPipeline: StubAudioPipeline(), transportFactory: { transport })
        let workspace = DesktopWorkspace(settings: settings, storage: DesktopMemoryConversationStorage([owner]),
            provider: StubTextProvider(), initialConversations: [owner], voiceCall: session)
        await session.startCall(workspace: workspace)
        defer { session.endCall() }
        _ = session.endFromTool(conversationID: owner.id, expectedEpoch: nil, immediate: false)
        socket.emit(["event_type": "output.audio.append", "data": Data(repeating: 1, count: 16_000).base64EncodedString()])
        socket.onClosed?("closed", false)
        XCTAssertEqual(audio.queued, 6_000)
        audio.drain()
        XCTAssertEqual(audio.queued, 2_000)
        try await Task.sleep(for: .milliseconds(1100))
        XCTAssertTrue(session.isActive)
        audio.drain()
        XCTAssertEqual(audio.played, 8_000)
        for _ in 0..<35 where session.isActive { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertFalse(session.isActive)
        XCTAssertNil(session.errorMessage)
    }

    func testPCMDelegationAndReconnectKeepTheirOwnState() async throws {
        let owner = DesktopConversation(), settings = makeSettings()
        settings.voiceSettings.callEngineMode = .dashscopeRealtime
        let transport = StubCascadedTransport()
        transport.handlesFullDuplexAudio = true
        let session = DesktopVoiceCallSession(
            permissionChecker: StubPermissionChecker(granted: true, message: nil, needsSettings: false),
            audioPipeline: StubAudioPipeline(), transportFactory: { transport })
        let workspace = DesktopWorkspace(settings: settings, storage: DesktopMemoryConversationStorage([owner]),
            provider: StubTextProvider(), initialConversations: [owner], voiceCall: session)
        await session.startCall(workspace: workspace)
        defer { session.endCall() }
        let callbacks = try XCTUnwrap(transport.callbacks)
        callbacks.onUserTurnCompleted?("u", "查日程")
        callbacks.onDelegationStarted?("old")
        callbacks.onUnexpectedDisconnect?("network", true)
        callbacks.onStatusChanged("过期进度", true)
        callbacks.onAssistantTranscriptDelta?("过期字幕", false)
        callbacks.onAssistantTranscriptCompleted?("过期字幕", false)
        callbacks.onRealtimePhaseChanged?(.acting)
        callbacks.onDelegationFinished?("old", false)
        XCTAssertEqual(session.phase, .reconnecting)
        XCTAssertNil(session.activeStatusLine)
        XCTAssertFalse(workspace.conversations[0].messages.contains { $0.text == "过期字幕" })
        for _ in 0..<30 where session.phase == .reconnecting { try await Task.sleep(for: .milliseconds(40)) }
        XCTAssertEqual(session.phase, .listening)
        _ = session.endFromTool(conversationID: owner.id, expectedEpoch: nil, immediate: false)
        callbacks.onAssistantTurnCompleted()
        callbacks.onDelegationStarted?("new")
        callbacks.onAssistantTurnCompleted()
        try await Task.sleep(for: .milliseconds(1100))
        XCTAssertTrue(session.isActive)
        callbacks.onDelegationFinished?("new", true)
        callbacks.onConnectionClosed?("finished")
        XCTAssertTrue(session.isActive)
        XCTAssertNil(session.errorMessage)
    }

    func testDuplexRetriesExpiredReuseButNotAuthenticationOrFirstHandshake() async throws {
        for status in [0, 404, 401, 403] {
            var count = 0
            var socket = DuplexSocket()
            let live = GeminiLiveVoiceTransport(configurationProvider: {
                .init(providerId: "test", providerName: "test", apiKey: "fixture", baseUrl: "https://relay.test")
            }, delegationExecutor: StubDelegationExecutor(), model: .duplex, createInteraction: { _ in
                count += 1
                return "id-\(count)"
            }, instructions: "Amber", webSocketFactory: { socket }, audioEngine: DuplexAudio())
            defer { live.stop() }
            try await live.start()
            live.stopForReconnect()
            socket = DuplexSocket()
            socket.handshake = "interaction.completed"
            if status != 0 { socket.upgradeStatus = status }
            do {
                try await live.start()
                XCTFail("Expected handshake failure")
            } catch let error as GeminiLiveError {
                XCTAssertEqual(error.isRecoverable, status == 0 || status == 404)
            }
            XCTAssertEqual(count, 1)
            if status == 0 || status == 404 {
                socket = DuplexSocket()
                try await live.start()
                XCTAssertEqual(count, 2)
                live.stop()
                socket = DuplexSocket()
                socket.upgradeStatus = 404
                do {
                    try await live.start()
                    XCTFail("Expected initial 404")
                } catch let error as GeminiLiveError {
                    XCTAssertFalse(error.isRecoverable)
                }
            }
        }
    }

    func testRealtimeToolHangupWaitsPastDelegationAndAcknowledgement() async throws {
        let conversation = DesktopConversation()
        let transport = StubCascadedTransport()
        transport.handlesFullDuplexAudio = true
        let session = DesktopVoiceCallSession(
            permissionChecker: StubPermissionChecker(granted: true, message: nil, needsSettings: false),
            audioPipeline: StubAudioPipeline(), transportFactory: { transport })
        let workspace = DesktopWorkspace(settings: makeSettings(), storage: DesktopMemoryConversationStorage([conversation]),
            provider: StubTextProvider(), initialConversations: [conversation], voiceCall: session)
        await session.startCall(workspace: workspace)
        defer { session.endCall() }
        let callbacks = try XCTUnwrap(transport.callbacks)
        callbacks.onAssistantTranscriptCompleted?("上一轮", false)
        XCTAssertTrue(session.sendCallText("聊完就挂吧"))
        let result = session.endFromTool(conversationID: conversation.id, expectedEpoch: nil, immediate: false)
        XCTAssertEqual(VoiceCallTool.resultStatus(result), "ending")
        try await Task.sleep(for: .milliseconds(1150))
        XCTAssertTrue(session.isActive)
        callbacks.onRealtimePhaseChanged?(.speaking)
        callbacks.onRealtimePhaseChanged?(.acting)
        callbacks.onAssistantTranscriptCompleted?("稍等一下", true)
        try await Task.sleep(for: .milliseconds(1150))
        XCTAssertTrue(session.isActive)
        callbacks.onAssistantTranscriptCompleted?("明天见", false)
        callbacks.onUserTranscriptDelta?("next", "还有一句")
        try await Task.sleep(for: .milliseconds(1150))
        XCTAssertTrue(session.isActive)
        callbacks.onAssistantTranscriptCompleted?("晚安", false)
        callbacks.onUserTurnCompleted?("noise", " \n")
        for _ in 0..<32 where session.isActive { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertFalse(session.isActive)
    }

    func testVoiceToolHangupWaitsForSpeechAndTail() async throws {
        let settings = makeSettings()
        let conversation = DesktopConversation()
        let backend = StubSpeechBackend()
        backend.holdPlayback = true
        let speech = DesktopSpeechPlayer(settings: settings, backend: backend)
        let transport = StubCascadedTransport()
        let session = DesktopVoiceCallSession(
            permissionChecker: StubPermissionChecker(granted: true, message: nil, needsSettings: false),
            audioPipeline: StubAudioPipeline(), speechPlayer: speech,
            asrFactory: { _ in StubASRService() }, transportFactory: { transport })
        let workspace = DesktopWorkspace(settings: settings, storage: DesktopMemoryConversationStorage([conversation]),
            provider: StubTextProvider(), initialConversations: [conversation], voiceCall: session)
        await session.startCall(workspace: workspace)
        defer { session.endCall() }
        session.handleCommittedUserTranscript("聊到这里吧，挂电话吧")
        let result = await workspace.voiceCallExecutor(for: conversation.id)(#"{"action":"end"}"#)
        XCTAssertEqual(VoiceCallTool.resultStatus(result), "ending")
        transport.callbacks?.onAssistantTextDelta("早点休息，明天再聊。")
        transport.callbacks?.onAssistantTurnCompleted()
        try await Task.sleep(for: .milliseconds(900))
        XCTAssertTrue(session.isActive)
        XCTAssertTrue(speech.isSpeaking)
        while speech.isSpeaking {
            let finish = try XCTUnwrap(backend.heldCompletion)
            backend.heldCompletion = nil
            finish()
        }
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertTrue(session.isActive)
        for _ in 0..<24 where session.isActive { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertFalse(session.isActive)
    }

    func testAutomaticSpeechPrivacyLengthAndVoiceReplay() throws {
        let suite = "amber.voice.auto.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = makeSettings(defaults: defaults)
        let backend = StubSpeechBackend()
        let player = DesktopSpeechPlayer(settings: settings, backend: backend)
        let text = DesktopMessage(role: .assistant, text: String(repeating: "好", count: 6100))
        player.announce([text], route: .headphones)
        XCTAssertTrue(backend.requests.isEmpty)
        settings.automaticSpeech = true
        XCTAssertTrue(makeSettings(defaults: defaults).automaticSpeech)
        player.announce([text], route: .speaker)
        XCTAssertTrue(backend.requests.isEmpty)
        player.announce([text], route: .headphones)
        XCTAssertEqual(backend.requests.last?.text.count, 6000)
        player.stop()

        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).wav")
        let voice = DesktopAudioPlayerController.voice
        defer {
            voice.stopAndCleanup()
            try? FileManager.default.removeItem(at: url)
            UserDefaults.standard.removeObject(forKey: "voice.heard." + VoiceMessageTool.cacheName(url.absoluteString))
        }
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16000))
        buffer.frameLength = 16000
        buffer.floatChannelData?[0].update(repeating: 0, count: 16000)
        try AVAudioFile(forWriting: url, settings: format.settings).write(from: buffer)
        var audio = DesktopAudioMedia(url: url.absoluteString, durationSeconds: 1)
        audio.voiceTranscript = "晚安"
        let reply = DesktopMessage(role: .assistant, text: "晚安", audios: [audio])
        player.announce([reply], route: .speaker)
        XCTAssertFalse(voice.isPlaying)
        settings.speakerPrivacy = false
        player.announce([reply], route: .speaker)
        XCTAssertTrue(voice.isPlaying)
        XCTAssertEqual(backend.requests.count, 1)
        voice.stopAndCleanup()
        settings.automaticSpeech = false
        let owner = UUID()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent(owner.uuidString.lowercased() + ".blobs")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = String(repeating: "a", count: 64) + ".wav"
        try FileManager.default.copyItem(at: url, to: directory.appendingPathComponent(file))
        DesktopConversationBlobResolver.register(directory: root)
        let blob = "amber-blob://\(owner.uuidString)/\(file)"
        defer { UserDefaults.standard.removeObject(forKey: "voice.heard." + VoiceMessageTool.cacheName(blob)) }
        let json = #"{"parts":[{"type":"audio","url":"\#(blob)","metadata":{"kind":"voice_message","transcript":"晚安","durationSeconds":1}}]}"#
        let restored = DesktopMessage(role: .assistant, text: "", canonicalJSON: json)
        let tools = DesktopReplyTools(settings: settings, owner: owner, history: [restored, text])
        XCTAssertTrue(tools.replayVoice())
        XCTAssertTrue(voice.isPlaying)
        XCTAssertTrue(voice.owns(try XCTUnwrap(restored.replyVoice)))
        tools.discard()
        XCTAssertFalse(tools.replayVoice())
        XCTAssertFalse(DesktopReplyTools(settings: settings, owner: UUID(), history: [text]).replayVoice())
    }

    func testVoiceToolHangupCannotEndRedialedCallOrAnotherConversation() async throws {
        let settings = makeSettings()
        let conversation = DesktopConversation(title: "通话工具测试")
        let speech = DesktopSpeechPlayer(settings: settings, backend: StubSpeechBackend())
        let transport = StubCascadedTransport()
        let session = DesktopVoiceCallSession(
            permissionChecker: StubPermissionChecker(granted: true, message: nil, needsSettings: false),
            audioPipeline: StubAudioPipeline(),
            speechPlayer: speech,
            asrFactory: { _ in StubASRService() },
            transportFactory: { transport }
        )
        let workspace = DesktopWorkspace(
            settings: settings,
            storage: DesktopMemoryConversationStorage([conversation]),
            provider: StubTextProvider(),
            initialConversations: [conversation],
            voiceCall: session
        )
        let end = #"{"action":"end"}"#
        let immediateEnd = #"{"action":"end","immediate":true}"#
        await session.startCall(workspace: workspace)
        let original = workspace.voiceCallExecutor(for: conversation.id)
        let other = workspace.voiceCallExecutor(for: UUID())
        let otherResult = await other(immediateEnd)
        XCTAssertEqual(VoiceCallTool.resultStatus(otherResult), "busy_in_other_conversation")
        let endResult = await original(end)
        XCTAssertEqual(VoiceCallTool.resultStatus(endResult), "ending")
        XCTAssertTrue(session.isActive)

        session.endCall()
        await session.startCall(workspace: workspace)
        let staleResult = await original(immediateEnd)
        XCTAssertEqual(VoiceCallTool.resultStatus(staleResult), "stale_call")
        try await Task.sleep(for: .milliseconds(900))
        XCTAssertTrue(session.isActive)

        let current = workspace.voiceCallExecutor(for: conversation.id)
        let endCurrentResult = await current(end)
        XCTAssertEqual(VoiceCallTool.resultStatus(endCurrentResult), "ending")
        for _ in 0..<25 where session.isActive { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertFalse(session.isActive)
        let idleResult = await current(end)
        XCTAssertEqual(VoiceCallTool.resultStatus(idleResult), "not_in_call")
    }

    func testVoiceCallPermissionDeniedEntersInlineFailedState() async {
        let settings = makeSettings()
        let workspace = DesktopWorkspace(
            settings: settings,
            storage: DesktopMemoryConversationStorage(),
            provider: StubTextProvider()
        )
        let session = DesktopVoiceCallSession(
            permissionChecker: StubPermissionChecker(granted: false, message: "需要麦克风权限", needsSettings: true),
            audioPipeline: StubAudioPipeline(),
            speechPlayer: DesktopSpeechPlayer(settings: settings, backend: StubSpeechBackend()),
            asrFactory: { _ in StubASRService() },
            transportFactory: { StubCascadedTransport() }
        )

        await session.startCall(workspace: workspace)
        XCTAssertEqual(session.phase, .failed)
        XCTAssertTrue(session.requiresSettingsRedirect)
        XCTAssertEqual(session.errorMessage, "需要麦克风权限")
        XCTAssertTrue(session.keepsCallSurfaceVisible)

        session.dismissFailedState()
        XCTAssertEqual(session.phase, .idle)
    }

    func testCreateCallRetries401WithForceRefreshAndExtractsJWTAccountId() async throws {
        // Build unsigned test JWT containing https://api.openai.com/auth.chatgpt_account_id
        let header = Data(#"{"alg":"RS256","typ":"JWT"}"#.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        let payload = Data(#"{"https://api.openai.com/auth":{"chatgpt_account_id":"acct_from_jwt_42"}}"#.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        let fakeJWT = "\(header).\(payload).sig"
        XCTAssertEqual(DesktopCodexRealtimeCredentialProvider.extractAccountIdFromJWT(fakeJWT), "acct_from_jwt_42")

        let unauthorized = HTTPURLResponse(
            url: CodexRealtimeWireProtocol.makeCreateCallURL(),
            statusCode: 401,
            httpVersion: "HTTP/1.1",
            headerFields: nil
        )!
        let ok = HTTPURLResponse(
            url: CodexRealtimeWireProtocol.makeCreateCallURL(),
            statusCode: 201,
            httpVersion: "HTTP/1.1",
            headerFields: ["Location": "https://chatgpt.com/backend-api/codex/realtime/calls/rtc_retry_401"]
        )!
        let http = StubHTTPTransport(responses: [
            (Data(#"{"error":{"message":"expired"}}"#.utf8), unauthorized),
            (Data("v=0\r\no=- 1 2 IN IP4 127.0.0.1\r\ns=-\r\nt=0 0\r\n".utf8), ok)
        ])
        let credProvider = StubCredentialProvider { forceRefresh in
            CodexRealtimeCredentials(
                accessToken: forceRefresh ? "fresh_tok" : "stale_tok",
                accountId: "acct_from_jwt_42",
                providerId: DesktopCodexVoiceAuthSlot.providerId
            )
        }
        let client = CodexRealtimeSignalingClient(credentialProvider: credProvider, httpTransport: http)
        let result = try await client.createCall(
            offerSDP: "v=0\r\no=- 1 1 IN IP4 127.0.0.1\r\ns=-\r\nt=0 0\r\n",
            instructions: "test"
        )
        XCTAssertEqual(result.callId, "rtc_retry_401")
        XCTAssertEqual(result.credentials.accessToken, "fresh_tok")
        let reqs = await http.recordedRequests()
        XCTAssertEqual(reqs.count, 2)
        XCTAssertEqual(reqs[0].value(forHTTPHeaderField: "Authorization"), "Bearer stale_tok")
        XCTAssertEqual(reqs[1].value(forHTTPHeaderField: "Authorization"), "Bearer fresh_tok")
    }

    @MainActor
    final class ControlledDelegationExecutor: CodexRealtimeDelegationExecuting {
        private var continuation: CheckedContinuation<CodexRealtimeDelegationOutcome, Error>?
        var isWaiting: Bool { continuation != nil }

        func executeDelegation(
            prompt: String,
            onStatus: @escaping @MainActor (String?) -> Void
        ) async throws -> String {
            try await executeDelegationWithOutcome(itemId: "delegation", prompt: prompt, onStatus: onStatus).text
        }

        func executeDelegationWithOutcome(
            itemId: String,
            prompt: String,
            onStatus: @escaping @MainActor (String?) -> Void
        ) async throws -> CodexRealtimeDelegationOutcome {
            onStatus("正在调用 macOS 主脑工具…")
            return try await withCheckedThrowingContinuation { cont in
                self.continuation = cont
            }
        }

        func complete(with outcome: CodexRealtimeDelegationOutcome) {
            let cont = continuation
            continuation = nil
            cont?.resume(returning: outcome)
        }

        func cancelActiveDelegation() {
            let cont = continuation
            continuation = nil
            cont?.resume(throwing: CancellationError())
        }
    }

    func testRealtimeErrorLocalizationAutoClearAndDelegationTimelineDeduplication() async throws {
        // 1. Prompt hardening & error localization
        let instructions = DesktopCodexRealtimePromptBuilder.buildInstructions(agentName: "Amber")
        XCTAssertTrue(instructions.contains("不要假装正在看屏幕"))
        XCTAssertTrue(instructions.contains("第一时间如实口头告知用户"))
        let frozen = DesktopAgentSoulStore.frozenFactoryDefaultPersonaSnapshotV1
        XCTAssertEqual(DesktopCodexRealtimePromptBuilder.buildInstructions(agentName: "Amber", soulMarkdown: frozen), instructions)
        let edited = frozen + "！"
        XCTAssertTrue(DesktopCodexRealtimePromptBuilder.buildInstructions(agentName: "Amber", soulMarkdown: edited).contains(edited))
        XCTAssertEqual(
            CodexRealtimeErrorLocalizer.localizeServerError(code: "invalid_request_error", rawMessage: "Invalid value: 'delegation.context_append'"),
            "实时语音服务未接受这次请求，请重试。"
        )

        // 2. Hidden delegation triggers excluded from DesktopTranscriptTurnGrouping & initial_items
        let hiddenTrigger = DesktopMessage(role: .user, text: "内部委派指令", isHiddenFromTimeline: true)
        let visibleUser = DesktopMessage(role: .user, text: "帮我看下终端状态")
        let mainBrainReply = DesktopMessage(role: .assistant, text: "【主脑权威回复】当前无运行任务。")
        let projected = DesktopTranscriptTurnGrouping.projectRows(
            messages: [visibleUser, hiddenTrigger, mainBrainReply],
            hidesToolCalls: false
        )
        XCTAssertEqual(projected.map(\.element.text), ["帮我看下终端状态", "【主脑权威回复】当前无运行任务。"])
        XCTAssertEqual(
            DesktopCodexRealtimePromptBuilder.buildInitialItems(from: [visibleUser, hiddenTrigger, mainBrainReply]).map(\.text),
            ["帮我看下终端状态", "【主脑权威回复】当前无运行任务。"]
        )

        // 3. Full realtime call: localized non-silent notice + auto-clear + ack-filler & summary dedup + phase recovery
        let settings = makeSettings()
        let conversation = DesktopConversation(title: "极速语音测试")
        let workspace = DesktopWorkspace(
            settings: settings,
            storage: DesktopMemoryConversationStorage([conversation]),
            provider: StubTextProvider(),
            initialConversations: [conversation]
        )
        let convID = try XCTUnwrap(workspace.selectedID)
        let creds = CodexRealtimeCredentials(accessToken: "tok", accountId: "acct", providerId: DesktopCodexVoiceAuthSlot.providerId)
        let okResponse = HTTPURLResponse(
            url: CodexRealtimeWireProtocol.makeCreateCallURL(),
            statusCode: 201,
            httpVersion: "HTTP/1.1",
            headerFields: ["Location": "https://chatgpt.com/backend-api/codex/realtime/calls/rtc_mac_dedup"]
        )!
        let ws = FakeWebSocketConnection()
        let client = CodexRealtimeSignalingClient(
            credentialProvider: StubCredentialProvider(result: .success(creds)),
            httpTransport: StubHTTPTransport(responses: [(Data("v=0\r\no=- 1 1 IN IP4 127.0.0.1\r\ns=-\r\nt=0 0\r\n".utf8), okResponse)]),
            webSocketConnector: ScriptedWebSocketConnector(outcomes: [.success(ws)])
        )
        let peer = StubPeerEngine()
        let controlled = ControlledDelegationExecutor()
        let transport = DesktopCodexRealtimeVoiceTransport(
            signalingClient: client,
            peerEngine: peer,
            delegationExecutor: controlled,
            instructions: instructions
        )
        let session = DesktopVoiceCallSession(
            permissionChecker: StubPermissionChecker(granted: true, message: nil, needsSettings: false),
            audioPipeline: StubAudioPipeline(),
            speechPlayer: DesktopSpeechPlayer(settings: settings, backend: StubSpeechBackend()),
            transportFactory: { transport },
            fallbackNoticeAutoClearSeconds: 0.15
        )

        await session.startCall(workspace: workspace)
        XCTAssertEqual(session.phase, .listening)

        // Server error -> localized Chinese fallbackNotice -> auto-clears
        ws.pushIncoming(#"{"type":"error","error":{"code":"invalid_request_error","message":"Invalid value: 'delegation.context_append'"}}"#)
        for _ in 0..<50 where session.fallbackNotice == nil {
            try await Task.sleep(for: .milliseconds(15))
        }
        XCTAssertEqual(session.fallbackNotice, "实时语音服务未接受这次请求，请重试。")
        XCTAssertNil(session.errorMessage)
        for _ in 0..<50 where session.fallbackNotice != nil {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertNil(session.fallbackNotice)

        // New user speech clears transient notice immediately
        ws.pushIncoming(#"{"type":"error","error":{"code":"rate_limit","message":"Too many requests"}}"#)
        for _ in 0..<50 where session.fallbackNotice == nil {
            try await Task.sleep(for: .milliseconds(15))
        }
        XCTAssertEqual(session.fallbackNotice, "实时语音请求过于频繁，请稍后再试。")
        ws.pushIncoming(#"{"type":"input_transcript.added","item":{"id":"u1","text":"查一下日志"}}"#)
        for _ in 0..<50 where session.fallbackNotice != nil || session.phase != .hearing {
            try await Task.sleep(for: .milliseconds(15))
        }
        XCTAssertNil(session.fallbackNotice)

        // Delegation starts -> flushes user bubble synchronously & enters .acting
        ws.pushIncoming(#"{"type":"delegation.created","item":{"id":"del_mac_1","type":"delegation","target":"client","content":[{"type":"input_text","text":"查看最新日志"}]}}"#)
        for _ in 0..<50 where !controlled.isWaiting {
            try await Task.sleep(for: .milliseconds(15))
        }
        XCTAssertEqual(session.phase, .acting)

        // The spoken acknowledgement belongs in the transcript; the task stays active.
        ws.pushIncoming(#"{"type":"output_transcript.added","item":{"id":"ack1","text":"好，我这就去看一下"}}"#)
        ws.pushIncoming(#"{"type":"turn.done","turn":{"id":"ack1","role":"assistant","transcript":"好，我这就去看一下"}}"#)
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertEqual(session.phase, .acting)
        let messagesDuringDelegation = workspace.conversations.first(where: { $0.id == convID })?.messages ?? []
        XCTAssertTrue(messagesDuringDelegation.contains { $0.isVoiceCallTranscript && $0.text.contains("这就去看一下") })
        let activeRows = DesktopTranscriptTurnGrouping.projectRows(messages: messagesDuringDelegation, hidesToolCalls: false)
        XCTAssertFalse(activeRows.contains { $0.element.text.contains("这就去看一下") })

        // User turn.done updates flushed bubble in-place (no duplicate)
        ws.pushIncoming(#"{"type":"turn.done","turn":{"id":"u1","role":"user","transcript":"查一下日志"}}"#)
        try await Task.sleep(for: .milliseconds(40))
        let userBubbles = (workspace.conversations.first(where: { $0.id == convID })?.messages ?? []).filter { $0.role == .user && !$0.isHiddenFromTimeline }
        XCTAssertEqual(userBubbles.count, 1)

        // The written reply stays visible, and the separate spoken reply belongs to the call.
        ws.pushIncoming(#"{"type":"output_transcript.added","item":{"id":"ack2","text":"稍等"}}"#)
        for _ in 0..<50 where !session.liveAgentCaption.contains("稍等") {
            try await Task.sleep(for: .milliseconds(15))
        }
        workspace.appendRealtimeVoiceTranscriptMessage(role: .assistant, text: "【主脑回复】没有异常错误。", in: convID)
        controlled.complete(with: CodexRealtimeDelegationOutcome(text: "没有异常错误。", producedVisibleTimelineReply: true))
        for _ in 0..<50 where session.phase != .listening || ws.recordedSent().isEmpty {
            try await Task.sleep(for: .milliseconds(15))
        }
        XCTAssertEqual(session.phase, .listening)

        peer.outputLevel = 0
        for _ in 0..<50 where session.levelMeter.outputLevel != 0 {
            try await Task.sleep(for: .milliseconds(15))
        }
        XCTAssertEqual(session.levelMeter.outputLevel, 0)
        let receipt = CrossDeviceReply(key: "buffer", conversationId: convID.uuidString, source: "手机", body: "buffer-test")
        XCTAssertTrue(session.receiveDeviceReply(receipt))
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertFalse(ws.recordedSent().contains { $0.contains("buffer-test") })

        ws.pushIncoming(#"{"type":"output_transcript.added","item":{"id":"sum1","text":"看完了，没有报错。"}}"#)
        ws.pushIncoming(#"{"type":"turn.done","turn":{"id":"ack2","role":"assistant","transcript":""}}"#)
        ws.pushIncoming(#"{"type":"turn.done","turn":{"id":"sum1","role":"assistant","transcript":""}}"#)
        try await Task.sleep(for: .milliseconds(40))
        let afterSummary = workspace.conversations.first(where: { $0.id == convID })?.messages ?? []
        XCTAssertTrue(afterSummary.contains { $0.isVoiceCallTranscript && $0.text == "看完了，没有报错。" })
        XCTAssertEqual(afterSummary.filter { $0.isVoiceCallTranscript && $0.role == .assistant }.map(\.text),
                       ["好，我这就去看一下", "稍等", "看完了，没有报错。"])
        let writtenRows = DesktopTranscriptTurnGrouping.projectRows(messages: afterSummary, hidesToolCalls: false)
        XCTAssertEqual(writtenRows.map(\.element.text), ["【主脑回复】没有异常错误。"])
        // The assistant has finished but the microphone is still active. Wait for both sides to be quiet.
        XCTAssertGreaterThanOrEqual(session.levelMeter.inputLevel, 0.08)
        session.pollProactiveVoice()
        XCTAssertFalse(ws.recordedSent().contains { $0.contains("buffer-test") })
        peer.inputLevel = 0
        for _ in 0..<100 where !ws.recordedSent().contains(where: { $0.contains("buffer-test") }) {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(session.levelMeter.inputLevel, 0)
        XCTAssertTrue(session.receiveDeviceReply(receipt))
        session.pollProactiveVoice()
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertEqual(ws.recordedSent().filter { $0.contains("buffer-test") }.count, 1)

        // Ordinary chitchat turn persists normally
        ws.pushIncoming(#"{"type":"turn.done","turn":{"id":"u2","role":"user","transcript":"太好了"}}"#)
        ws.pushIncoming(#"{"type":"turn.done","turn":{"id":"a2","role":"assistant","transcript":"有需要再告诉我。"}}"#)
        for _ in 0..<50 {
            let msgs = workspace.conversations.first(where: { $0.id == convID })?.messages ?? []
            if msgs.contains(where: { $0.role == .assistant && $0.text == "有需要再告诉我。" }) { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        let finalMsgs = workspace.conversations.first(where: { $0.id == convID })?.messages ?? []
        XCTAssertTrue(finalMsgs.contains { $0.role == .assistant && $0.text == "有需要再告诉我。" })

        session.endCall()
    }

    func testPostCallMinutesReplaceOriginalCardAndRetryOnce() async throws {
        let settings = makeSettings()
        var config = try XCTUnwrap(settings.selectedProvider)
        config.modelID = "voice-test"
        try settings.saveProvider(config, apiKey: "test-key")
        let conversation = DesktopConversation(title: "纪要")
        let provider = StubTextProvider()
        let workspace = DesktopWorkspace(settings: settings, storage: DesktopMemoryConversationStorage([conversation]),
                                         provider: provider, initialConversations: [conversation])
        let id = "test-minutes"
        workspace.appendRealtimeVoiceTranscriptMessage(role: .user, text: "下周五安排一次评审会议", callID: id, in: conversation.id)
        workspace.appendVoiceCallSummaryMarker(callID: id, durationSeconds: 12, turnCount: 1, in: conversation.id)
        func marker() -> DesktopMessage? { workspace.selectedConversation?.messages.last }
        let original = try XCTUnwrap(marker())
        XCTAssertEqual(original.voiceCallSummary?.digest.digestStatus, .generating)
        for _ in 0..<100 where marker()?.voiceCallSummary?.digest.digestStatus == .generating { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(marker()?.voiceCallSummary?.digest.digestStatus, .failed)
        XCTAssertEqual(marker()?.voiceCallSummary?.digest.keyPoints, [])
        provider.response = #"{"title":"确认下周评审会议安排","overview":"约定周五评审。","key_points":["周五召开评审会。"],"action_items":["准备会议"]}"#
        for _ in 0..<2 {
            workspace.retryVoiceMinutes(id, in: conversation.id)
            workspace.retryVoiceMinutes(id, in: conversation.id)
            XCTAssertEqual(marker()?.voiceCallSummary?.digest.digestStatus, .generating)
            for _ in 0..<100 where marker()?.voiceCallSummary?.digest.digestStatus == .generating { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertEqual(marker()?.voiceCallSummary?.digest.digestStatus, .ready)
            XCTAssertEqual(marker()?.voiceCallSummary?.digest.actionItems, ["准备会议"])
            XCTAssertEqual(marker()?.id, original.id)
        }
        XCTAssertEqual(provider.requests.count, 3)
        XCTAssertEqual(provider.requests.last?.selectedModel?.temperature, 0.2)
        XCTAssertEqual(provider.requests.last?.selectedModel?.reasoning, .off)
        XCTAssertEqual(provider.requests.last?.selectedModel?.maxOutputTokens, 1600)
        XCTAssertEqual(workspace.selectedConversation?.messages.count, 2)
        let previous = try XCTUnwrap(marker()?.voiceCallSummary?.digest)
        provider.response = nil
        workspace.retryVoiceMinutes(id, in: conversation.id)
        let pending = try XCTUnwrap(marker()?.voiceCallSummary?.digest)
        XCTAssertNotNil(pending.generationOwner)
        XCTAssertEqual(pending.keyPoints, previous.keyPoints)
        XCTAssertEqual(pending.actionItems, previous.actionItems)
        var changed = try XCTUnwrap(marker()?.voiceCallSummary)
        changed.durationSeconds = 18
        let index = try XCTUnwrap(workspace.conversations.firstIndex(where: { $0.id == conversation.id }))
        let row = workspace.conversations[index].messages.count - 1
        workspace.conversations[index].messages[row].applyVoiceCallSummary(changed)
        for _ in 0..<100 where marker()?.voiceCallSummary?.digest.digestStatus == .generating {
            try await Task.sleep(for: .milliseconds(10))
        }
        let restored = try XCTUnwrap(marker()?.voiceCallSummary)
        XCTAssertEqual(restored.durationSeconds, 18)
        XCTAssertEqual(restored.digest.digestStatus, .ready)
        XCTAssertEqual(restored.digest.markdown, previous.markdown)
        XCTAssertNotNil(restored.digest.digestError)
        XCTAssertNil(restored.digest.generationOwner)
        XCTAssertFalse(VoiceMinutesAttempt.isActive(pending.generationOwner))
        provider.response = #"{"overview":"旧请求"}"#
        workspace.retryVoiceMinutes(id, in: conversation.id)
        let stale = try XCTUnwrap(marker()?.voiceCallSummary?.digest.generationOwner)
        var replacement = restored
        replacement.minutes = .init(digestStatus: .ready, overview: "新纪要")
        workspace.conversations[index].messages[row].applyVoiceCallSummary(replacement)
        for _ in 0..<100 where VoiceMinutesAttempt.isActive(stale) { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(VoiceMinutesAttempt.isActive(stale))
        XCTAssertEqual(marker()?.voiceCallSummary?.digest.overview, "新纪要")
    }

    func testCascadedSpeechRemainsInCardDuringStreamingAndAfterHangup() async throws {
        let settings = makeSettings()
        var config = try XCTUnwrap(settings.selectedProvider)
        config.modelID = "voice-test"
        try settings.saveProvider(config, apiKey: "test-key")
        let conversation = DesktopConversation(title: "级联通话")
        let provider = StubTextProvider()
        provider.completesImmediately = false
        let workspace = DesktopWorkspace(settings: settings, storage: DesktopMemoryConversationStorage([conversation]),
                                         provider: provider, initialConversations: [conversation])
        let callID = "cascaded-call"
        let transport = DesktopCascadedVoiceCallTransport(workspace: workspace, voiceCallID: callID)
        try await transport.submitUserUtterance("你好")
        let token = try XCTUnwrap(workspace.activeTaskOrder.last)
        func visibleRows() -> [DesktopMessage] {
            DesktopTranscriptTurnGrouping.projectRows(
                messages: workspace.selectedConversation?.messages ?? [], hidesToolCalls: false
            ).map(\.element)
        }
        XCTAssertTrue(visibleRows().isEmpty)
        workspace.apply([.snapshot(text: "你", reasoning: "")], for: conversation.id, token: token)
        XCTAssertTrue(visibleRows().isEmpty)
        let toolStep = DesktopMessage(role: .assistant, text: "", tools: [DesktopToolCall(id: "lookup", name: "search")])
        let spokenReply = DesktopMessage(role: .assistant, text: "你好呀", state: .streaming)
        workspace.apply([.transcript([toolStep, spokenReply])], for: conversation.id, token: token)
        XCTAssertEqual(visibleRows().map(\.id), [toolStep.id])
        transport.stop()
        workspace.appendVoiceCallSummaryMarker(callID: callID, durationSeconds: 8, turnCount: 1, in: conversation.id)
        XCTAssertEqual(visibleRows().compactMap(\.voiceCallSummary).count, 1)
        XCTAssertFalse(visibleRows().contains { $0.id == spokenReply.id })
        let entries = DesktopVoiceCallCardModel.transcriptEntries(forCallID: callID, in: workspace.selectedConversation?.messages ?? [])
        XCTAssertEqual(entries.map(\.text), ["你好", "你好呀"])
    }

    func testRealtimeIdentityUsesOnlyTheOwningSpecialistInstructions() async throws {
        let settings = makeSettings()
        let main = DesktopConversation(title: "主会话")
        let transport = StubCascadedTransport()
        transport.handlesFullDuplexAudio = true
        let session = DesktopVoiceCallSession(
            permissionChecker: StubPermissionChecker(granted: true, message: nil, needsSettings: false),
            audioPipeline: StubAudioPipeline(), transportFactory: { transport })
        let workspace = DesktopWorkspace(settings: settings, storage: DesktopMemoryConversationStorage([main]),
            provider: StubTextProvider(), initialConversations: [main], voiceCall: session)
        try workspace.agentSoul.update(displayName: "MainOnly", soulMarkdown: "PrivateMainInstructions")
        let bot = try workspace.createSpecialistBot(name: "BotOnly", rolePrompt: "SpecialistInstructions")
        await session.startCall(workspace: workspace)
        defer { session.endCall() }
        XCTAssertEqual(session.agentDisplayName, bot.name)
        workspace.select(main.id)
        let identity = workspace.voiceIdentity(for: session.callOwnerID)
        let prompt = DesktopCodexRealtimePromptBuilder.buildInstructions(agentName: identity.name,
            soulMarkdown: identity.instructions)
        XCTAssertTrue(prompt.contains(bot.name))
        XCTAssertTrue(prompt.contains(bot.instructions))
        XCTAssertFalse(prompt.contains("MainOnly") || prompt.contains("PrivateMainInstructions"))
        let mainIdentity = workspace.voiceIdentity(for: main.id)
        XCTAssertEqual(mainIdentity.name, "MainOnly")
        XCTAssertTrue(mainIdentity.instructions.contains("PrivateMainInstructions"))
    }

    func testQuitFlushesRealtimeTailAndOneSummaryAfterSwitchingBeyondEvictionLimit() async throws {
        let owner = DesktopConversation(title: "call")
        let others = (0..<7).map { DesktopConversation(title: "other-\($0)") }
        let storage = DesktopMemoryConversationStorage([owner] + others)
        let transport = StubCascadedTransport()
        transport.handlesFullDuplexAudio = true
        let session = DesktopVoiceCallSession(
            permissionChecker: StubPermissionChecker(granted: true, message: nil, needsSettings: false),
            audioPipeline: StubAudioPipeline(), transportFactory: { transport })
        let workspace = DesktopWorkspace(settings: makeSettings(), storage: storage, provider: StubTextProvider(),
            voiceCall: session)
        await workspace.waitUntilLoaded()
        workspace.select(owner.id)
        await workspace.waitUntilSelectedConversationLoaded()
        await session.startCall(workspace: workspace)
        defer { session.endCall() }
        for other in others {
            workspace.select(other.id)
            await workspace.waitUntilSelectedConversationLoaded()
        }
        XCTAssertTrue(workspace.loadedConversationIDs.contains(owner.id))
        XCTAssertFalse(workspace.loadedConversationIDs.contains(others[0].id))
        let callbacks = try XCTUnwrap(transport.callbacks)
        callbacks.onUserTranscriptDelta?("u", "未提交的提问")
        callbacks.onAssistantTranscriptDelta?("最后的答复", false)
        workspace.beginTermination()
        session.endCall()
        let flushed = await workspace.flush()
        XCTAssertTrue(flushed)
        let messages = try XCTUnwrap(storage.values.first { $0.id == owner.id }?.messages)
        XCTAssertEqual(messages.filter(\.isVoiceCallTranscript).map(\.text), ["未提交的提问", "最后的答复"])
        XCTAssertEqual(messages.compactMap(\.voiceCallSummary).count, 1)
        XCTAssertTrue(storage.values.filter { $0.id != owner.id }.allSatisfy { $0.messages.isEmpty })
        workspace.evictInactiveConversations()
        XCTAssertFalse(workspace.loadedConversationIDs.contains(owner.id))
    }

    func testDelegationAfterSwitchStaysInCallConversation() async throws {
        let settings = makeSettings()
        var config = try XCTUnwrap(settings.selectedProvider)
        config.modelID = "voice-test"
        try settings.saveProvider(config, apiKey: "test-key")
        let original = DesktopConversation(title: "通话")
        let other = DesktopConversation(title: "浏览")
        let workspace = DesktopWorkspace(settings: settings, storage: DesktopMemoryConversationStorage([original, other]),
                                         provider: StubTextProvider(), initialConversations: [original, other])
        workspace.select(original.id)
        let transport = DesktopCascadedVoiceCallTransport(workspace: workspace)
        defer { transport.stop() }
        workspace.select(other.id)
        try await transport.submitDelegationUtterance("只属于原会话", itemId: "d1")
        XCTAssertEqual(workspace.selectedID, other.id)
        XCTAssertTrue(workspace.conversations.first { $0.id == original.id }?.messages.contains { $0.isHiddenFromTimeline } == true)
        XCTAssertTrue(workspace.selectedConversation?.messages.isEmpty == true)
    }

    #if !AMBER_MAC_PREVIEW
    func testVoiceDelegationAndFinalTranscriptSurviveKMPReload() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let storage = DesktopKMPConversationStorage(directory: directory)
        let user = DesktopMessage(role: .user, text: "帮我")
        var trigger = try DesktopKMPProvider().userMessage(id: UUID(), text: "内部任务", attachments: [])
        try trigger.markVoiceDelegation(itemId: "delegation-1")
        var conversation = DesktopConversation(title: "通话")
        conversation.messages = [user, trigger]
        let saved = try await storage.save(conversation)
        let workspace = DesktopWorkspace(settings: makeSettings(), storage: storage,
                                         provider: StubTextProvider(), initialConversations: [saved])
        workspace.updateRealtimeVoiceTranscriptMessage(id: user.id, text: "帮我查日程", in: saved.id)
        await workspace.persistence?.value
        let reloaded = try await DesktopKMPConversationStorage(directory: directory).load(saved.id)
        let rows = DesktopTranscriptTurnGrouping.projectRows(messages: try XCTUnwrap(reloaded).messages, hidesToolCalls: false)
        XCTAssertEqual(rows.map(\.element.text), ["帮我查日程"])
        XCTAssertTrue(reloaded?.messages.last?.isHiddenFromTimeline == true)
    }
    #endif

    func testVoiceCallAcquiresAndReleasesSleepPreventionAcrossNormalFailureAndDeinit() async {
        final class SpySleepPreventer: DesktopVoiceCallSleepPreventing, @unchecked Sendable {
            private let lock = NSLock()
            private var _beginCount = 0
            private var _endCount = 0
            private var _isActive = false

            var beginCount: Int { lock.withLock { _beginCount } }
            var endCount: Int { lock.withLock { _endCount } }
            var isActive: Bool { lock.withLock { _isActive } }

            func begin() {
                lock.withLock {
                    _beginCount += 1
                    _isActive = true
                }
            }

            func end() {
                lock.withLock {
                    if _isActive {
                        _endCount += 1
                        _isActive = false
                    }
                }
            }
        }

        final class FailingAudioPipeline: DesktopVoiceAudioPipelineControlling {
            var currentRoute: VoiceAudioRoute = .speaker
            var supportsAutomaticBargeIn = true
            var isMuted = false
            var onAudioBuffer: ((AVAudioPCMBuffer) -> Void)?
            var onInputLevelChanged: ((Float) -> Void)?
            var onSpeechActivityChanged: ((Bool) -> Void)?
            var onBargeInDetected: (() -> Void)?
            var onRouteChanged: ((VoiceAudioRoute) -> Void)?

            func start() async throws { throw DesktopRuntimeError.message("simulated mic failure") }
            func stop() {}
            func setMuted(_ muted: Bool) { isMuted = muted }
            func setAgentSpeaking(_ speaking: Bool, allowAutoBargeIn: Bool) {}
            func playReadyCue() {}
            func playSubtleThinkingCue() {}
        }

        let settings = makeSettings()
        let conversation = DesktopConversation(title: "休眠保活测试")
        let workspace = DesktopWorkspace(
            settings: settings,
            storage: DesktopMemoryConversationStorage([conversation]),
            provider: StubTextProvider(),
            initialConversations: [conversation]
        )
        let spy = SpySleepPreventer()

        // 1. Normal start & hangup pairs begin/end cleanly
        let session = DesktopVoiceCallSession(
            permissionChecker: StubPermissionChecker(granted: true, message: nil, needsSettings: false),
            audioPipeline: StubAudioPipeline(),
            speechPlayer: DesktopSpeechPlayer(settings: settings, backend: StubSpeechBackend()),
            asrFactory: { _ in StubASRService() },
            transportFactory: { StubCascadedTransport() },
            sleepPreventer: spy
        )
        await session.startCall(workspace: workspace)
        XCTAssertEqual(session.phase, .listening)
        XCTAssertEqual(spy.beginCount, 1)
        XCTAssertTrue(spy.isActive)

        session.endCall()
        XCTAssertEqual(spy.endCount, 1)
        XCTAssertFalse(spy.isActive)

        // 2. Start failure releases sleep prevention immediately
        let failingSession = DesktopVoiceCallSession(
            permissionChecker: StubPermissionChecker(granted: true, message: nil, needsSettings: false),
            audioPipeline: FailingAudioPipeline(),
            speechPlayer: DesktopSpeechPlayer(settings: settings, backend: StubSpeechBackend()),
            asrFactory: { _ in StubASRService() },
            transportFactory: { StubCascadedTransport() },
            sleepPreventer: spy
        )
        await failingSession.startCall(workspace: workspace)
        XCTAssertEqual(failingSession.phase, .failed)
        XCTAssertEqual(spy.beginCount, 2)
        XCTAssertEqual(spy.endCount, 2)
        XCTAssertFalse(spy.isActive)

        // 3. Deallocation mid-call releases sleep prevention via deinit
        do {
            var transientSession: DesktopVoiceCallSession? = DesktopVoiceCallSession(
                permissionChecker: StubPermissionChecker(granted: true, message: nil, needsSettings: false),
                audioPipeline: StubAudioPipeline(),
                speechPlayer: DesktopSpeechPlayer(settings: settings, backend: StubSpeechBackend()),
                asrFactory: { _ in StubASRService() },
                transportFactory: { StubCascadedTransport() },
                sleepPreventer: spy
            )
            await transientSession?.startCall(workspace: workspace)
            XCTAssertTrue(spy.isActive)
            transientSession = nil
        }
        XCTAssertEqual(spy.beginCount, 3)
        XCTAssertEqual(spy.endCount, 3)
        XCTAssertFalse(spy.isActive)
    }

    // MARK: - Gemini Transcribe Live 1 (macOS Credential Reuse, Permission Gating & Fallback)

    func testDesktopGeminiLiveConfigurationPriorityAndPersistence() throws {
        let credentials = DesktopMemoryCredentials()
        let voiceSecrets = DesktopMemoryVoiceSecretStore()
        let settings = makeSettings(credentials: credentials, voiceSecrets: voiceSecrets)

        XCTAssertNil(settings.resolvedGeminiLiveConfiguration())

        // 1. Falls back to configured Google Gemini API-key chat provider
        let geminiProvider = DesktopProviderConfiguration(
            name: "Google Gemini",
            kind: .gemini,
            baseURL: "https://generativelanguage.googleapis.com/v1beta",
            modelID: "gemini-2.5-flash"
        )
        let oauthProvider = DesktopProviderConfiguration(
            name: "Antigravity OAuth",
            kind: .gemini,
            baseURL: "https://cloudcode-pa.googleapis.com",
            models: [DesktopModelConfiguration(modelID: "gemini-2.5-pro")],
            authMode: .antigravityOAuth
        )
        try settings.saveProvider(oauthProvider, apiKey: "oauth-ignored-key")
        try settings.saveProvider(geminiProvider, apiKey: "chat-gemini-mac-key")

        let fromChat = try XCTUnwrap(settings.resolvedGeminiLiveConfiguration())
        XCTAssertEqual(fromChat.apiKey, "chat-gemini-mac-key")
        XCTAssertEqual(fromChat.providerName, "Google Gemini")

        // 2. Dedicated voice Keychain slot takes priority over chat provider
        try settings.saveGeminiLiveConfiguration(
            apiKey: "dedicated-mac-voice-key",
            baseUrl: "https://relay.mac.example.com/v1beta"
        )
        let fromVoiceSlot = try XCTUnwrap(settings.resolvedGeminiLiveConfiguration())
        XCTAssertEqual(fromVoiceSlot.providerId, IOSCredentialSideTable.geminiLiveCredentials)
        XCTAssertEqual(fromVoiceSlot.apiKey, "dedicated-mac-voice-key")
        XCTAssertEqual(fromVoiceSlot.baseUrl, "https://relay.mac.example.com/v1beta")
    }

    func testDesktopVoiceCallSessionGeminiTranscribeFallbackAndPermissionGating() async throws {
        try await checkStreamingPermissionFallback(.geminiTranscribeLive)
    }

    func testQwenAudio4ASRPermissionAndFallback() async throws {
        try await checkStreamingPermissionFallback(.qwenAudio4ASR)
    }

    private func checkStreamingPermissionFallback(_ selection: IOSVoiceASRMode) async throws {
        let missingNotice = selection == .qwenAudio4ASR ? QwenAudio4ASRWireProtocol.Failure.missingKey.notice : GeminiTranscribeWireProtocol.missingKeyNotice
        let invalidNotice = selection == .qwenAudio4ASR ? QwenAudio4ASRWireProtocol.Failure.invalidKey.notice : GeminiTranscribeWireProtocol.invalidKeyNotice
        @MainActor
        final class RecordingDesktopPermissionChecker: DesktopVoiceCallPermissionChecking {
            var requestedSpeechRecognition: [Bool] = []
            var granted = true
            func ensurePermissions(requireSpeechRecognition: Bool) async -> (granted: Bool, message: String?, needsSettings: Bool) {
                requestedSpeechRecognition.append(requireSpeechRecognition)
                return (granted, granted ? nil : "缺少权限", !granted)
            }
            func openSystemSettings() {}
        }

        @MainActor
        final class FallbackSpyASR: VoiceASRServiceProtocol {
            var onPartialTranscript: ((String) -> Void)?
            var onFinalTranscript: ((String) -> Void)?
            var onError: ((String) -> Void)?
            var onFallbackToSystemRequested: ((String) -> Void)?
            var startCount = 0
            var teardownCount = 0
            func startListening(languageCode: String) { startCount += 1 }
            func appendAudioBuffer(_ buffer: AVAudioPCMBuffer) {}
            func notifySpeechActivity(_ isSpeaking: Bool) {}
            func commitNow() {}
            func stopListening() {}
            func teardown() { teardownCount += 1 }
        }

        let settings = makeSettings()
        var voicePrefs = settings.voiceSettings
        voicePrefs.callEngineMode = .cascaded
        voicePrefs.asrMode = selection
        settings.voiceSettings = voicePrefs

        let conversation = DesktopConversation(title: "Gemini Transcribe 测试")
        let workspace = DesktopWorkspace(
            settings: settings,
            storage: DesktopMemoryConversationStorage([conversation]),
            provider: StubTextProvider(),
            initialConversations: [conversation]
        )

        // Case 1: Missing Key -> auto-downgrades to system ASR, requests speech permission, shows notice, preserves preference
        let missingPerm = RecordingDesktopPermissionChecker()
        let missingSession = DesktopVoiceCallSession(
            permissionChecker: missingPerm,
            audioPipeline: StubAudioPipeline(),
            speechPlayer: DesktopSpeechPlayer(settings: settings, backend: StubSpeechBackend()),
            asrFactory: { mode in
                XCTAssertEqual(mode, .onDevicePreferred)
                return FallbackSpyASR()
            },
            transportFactory: { StubCascadedTransport() },
            sleepPreventer: DesktopNoopSleepPreventer()
        )
        await missingSession.startCall(workspace: workspace)
        XCTAssertEqual(missingSession.phase, .listening)
        XCTAssertEqual(missingPerm.requestedSpeechRecognition, [true])
        XCTAssertEqual(missingSession.fallbackNotice, missingNotice)
        XCTAssertEqual(settings.voiceSettings.asrMode, selection)
        missingSession.endCall()

        // Case 2: Valid Key -> skips SFSpeechRecognizer permission, and handles runtime fallback seamlessly
        if selection == .qwenAudio4ASR {
            try settings.saveDashScopeRealtime(apiKey: "fixture-key", baseUrl: "https://dashscope.aliyuncs.com")
        } else {
            try settings.saveGeminiLiveConfiguration(apiKey: "valid-mac-gemini-key")
        }
        let validPerm = RecordingDesktopPermissionChecker()
        var createdModes: [IOSVoiceASRMode] = []
        var createdASRs: [FallbackSpyASR] = []
        let transport = StubCascadedTransport()
        let validSession = DesktopVoiceCallSession(
            permissionChecker: validPerm,
            audioPipeline: StubAudioPipeline(),
            speechPlayer: DesktopSpeechPlayer(settings: settings, backend: StubSpeechBackend()),
            asrFactory: { mode in
                createdModes.append(mode)
                let spy = FallbackSpyASR()
                createdASRs.append(spy)
                return spy
            },
            transportFactory: { transport },
            sleepPreventer: DesktopNoopSleepPreventer()
        )
        await validSession.startCall(workspace: workspace)
        XCTAssertEqual(validSession.phase, .listening)
        XCTAssertEqual(validPerm.requestedSpeechRecognition, [false])
        XCTAssertEqual(createdModes, [selection])

        // Trigger runtime 401 fallback -> tears down streaming ASR, swaps to system ASR, and processes next turn cleanly
        createdASRs[0].onFallbackToSystemRequested?(invalidNotice)
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertEqual(createdASRs[0].teardownCount, 1)
        XCTAssertEqual(validPerm.requestedSpeechRecognition, [false, true])
        XCTAssertEqual(createdModes, [selection, .onDevicePreferred])
        XCTAssertEqual(validSession.fallbackNotice, invalidNotice)
        XCTAssertEqual(createdASRs.count, 2)
        XCTAssertEqual(createdASRs[1].startCount, 1)

        createdASRs[1].onFinalTranscript?("切回系统识别后的第一句")
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(transport.submittedTexts, ["切回系统识别后的第一句"])
        validSession.endCall()

        await validSession.startCall(workspace: workspace)
        validPerm.granted = false
        createdASRs.last?.onFallbackToSystemRequested?(GeminiTranscribeWireProtocol.networkFallbackNotice)
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertEqual(validSession.phase, .failed)
        XCTAssertEqual(validSession.errorMessage, GeminiTranscribeWireProtocol.systemUnavailableNotice)
        XCTAssertTrue(validSession.requiresSettingsRedirect)
        validSession.endCall()
    }

    func testDesktopRapidBargeInEscalatesPatienceFloorAndResetsAfterCleanReplyOrLateInterrupt() async throws {
        @MainActor
        final class PatienceSpyASR: VoiceASRServiceProtocol {
            var onPartialTranscript: ((String) -> Void)?
            var onFinalTranscript: ((String) -> Void)?
            var onError: ((String) -> Void)?
            var recordedFloors: [TimeInterval] = []
            var lastFloor: TimeInterval? { recordedFloors.last }
            func startListening(languageCode: String) {}
            func appendAudioBuffer(_ buffer: AVAudioPCMBuffer) {}
            func notifySpeechActivity(_ isSpeaking: Bool) {}
            func commitNow() {}
            func stopListening() {}
            func setEndpointSilenceFloor(_ seconds: TimeInterval) { recordedFloors.append(seconds) }
        }

        let settings = makeSettings()
        var voicePrefs = settings.voiceSettings
        voicePrefs.callEngineMode = .cascaded
        settings.voiceSettings = voicePrefs
        let conversation = DesktopConversation(title: "打断耐心测试")
        let workspace = DesktopWorkspace(
            settings: settings,
            storage: DesktopMemoryConversationStorage([conversation]),
            provider: StubTextProvider(),
            initialConversations: [conversation]
        )

        let speechBackend = StubSpeechBackend()
        let speech = DesktopSpeechPlayer(settings: settings, backend: speechBackend)
        let pipeline = StubAudioPipeline()
        let asr = PatienceSpyASR()
        let transport = StubCascadedTransport()
        @MainActor final class FakeUptimeClock { var now: TimeInterval = 200.0 }
        let clock = FakeUptimeClock()

        let session = DesktopVoiceCallSession(
            permissionChecker: StubPermissionChecker(granted: true, message: nil, needsSettings: false),
            audioPipeline: pipeline,
            speechPlayer: speech,
            asrFactory: { _ in asr },
            transportFactory: { transport },
            sleepPreventer: DesktopNoopSleepPreventer(),
            uptimeProvider: { clock.now }
        )

        await session.startCall(workspace: workspace)
        defer { session.endCall() }
        XCTAssertEqual(session.activeEndpointSilenceFloorSeconds, 0, accuracy: 0.001)
        XCTAssertEqual(asr.lastFloor ?? -1, 0, accuracy: 0.001)

        // 1. Rapid interrupt during `.thinking` -> 2.4s floor.
        asr.onFinalTranscript?("我还没说完")
        XCTAssertEqual(session.phase, .thinking)
        clock.now += 0.4
        session.interruptAndListen()
        XCTAssertEqual(session.activeEndpointSilenceFloorSeconds, 2.40, accuracy: 0.001)
        XCTAssertEqual(asr.lastFloor ?? -1, 2.40, accuracy: 0.001)

        // 2. Consecutive rapid interrupt within 5s of `.speaking` -> 3.2s floor.
        asr.onFinalTranscript?("再补一句")
        clock.now += 0.3
        transport.callbacks?.onAssistantTextDelta("好的")
        clock.now += 6 // no complete sentence to play yet
        transport.callbacks?.onAssistantTextDelta("，我记下了。")
        XCTAssertEqual(session.phase, .speaking)
        clock.now += 1.5
        pipeline.onSpeechActivityChanged?(true)
        pipeline.onBargeInDetected?()
        XCTAssertEqual(asr.lastFloor, 3.2)
        transport.callbacks?.onAssistantTurnCompleted()
        for _ in 0..<50 where session.phase == .speaking {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(asr.lastFloor, 3.2)
        clock.now += 5
        asr.onFinalTranscript?("前面还有个细节")
        XCTAssertEqual(session.phase, .thinking)
        XCTAssertEqual(session.activeEndpointSilenceFloorSeconds, 3.20, accuracy: 0.001)
        XCTAssertEqual(asr.lastFloor ?? -1, 3.20, accuracy: 0.001)

        // 3. Clean completion resets floor to 0.
        clock.now += 0.3
        transport.callbacks?.onAssistantTextDelta("明白。")
        transport.callbacks?.onAssistantTurnCompleted()
        for _ in 0..<50 where session.phase != .listening {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(session.activeEndpointSilenceFloorSeconds, 0, accuracy: 0.001)
        XCTAssertEqual(asr.lastFloor ?? -1, 0, accuracy: 0.001)

        // 4. Late interruption (> 5.0s into speaking) does NOT trigger patience floor.
        asr.onFinalTranscript?("讲个长故事")
        clock.now += 0.3
        transport.callbacks?.onAssistantTextDelta("很久以前有一座海边灯塔。")
        XCTAssertEqual(session.phase, .speaking)
        clock.now += 8.0
        session.interruptAndListen()
        XCTAssertEqual(session.activeEndpointSilenceFloorSeconds, 0, accuracy: 0.001)
        XCTAssertEqual(asr.lastFloor ?? -1, 0, accuracy: 0.001)

        // 5. Brief noise during speaking without transcript returns cleanly to `.listening` and resets patience.
        asr.onFinalTranscript?("继续说")
        clock.now += 0.3
        transport.callbacks?.onAssistantTextDelta("好的，接下来是第二段。")
        XCTAssertEqual(session.phase, .speaking)
        clock.now += 1.0
        pipeline.onSpeechActivityChanged?(true)
        pipeline.onBargeInDetected?()
        pipeline.onSpeechActivityChanged?(false)
        transport.callbacks?.onAssistantTurnCompleted()
        for _ in 0..<50 where session.phase == .speaking {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(session.phase, .listening)
        XCTAssertEqual(session.activeEndpointSilenceFloorSeconds, 0, accuracy: 0.001)
        XCTAssertEqual(asr.lastFloor ?? -1, 0, accuracy: 0.001)
    }

}

private final class DesktopNoopSleepPreventer: DesktopVoiceCallSleepPreventing, @unchecked Sendable {
    func begin() {}
    func end() {}
}
