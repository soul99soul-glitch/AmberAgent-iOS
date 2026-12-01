import AVFoundation
import Foundation
import XCTest
@testable import AmberMac

@MainActor
final class DesktopVoiceAndRealtimeTests: XCTestCase {

    override func tearDown() {
        VoiceCallRuntimeRegistry.shared.resetForTesting()
        super.tearDown()
    }

    // MARK: - Helpers & Stubs

    private func makeSettings(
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

    private struct StubCredentialProvider: CodexRealtimeCredentialProviding {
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

    private actor StubHTTPTransport: CodexRealtimeHTTPTransport {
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

    private actor SleepRecorder {
        private var delays: [Int] = []
        func record(_ ms: Int) { delays.append(ms) }
        func recorded() -> [Int] { delays }
    }

    private final class FakeWebSocketConnection: CodexRealtimeWebSocketConnection, @unchecked Sendable {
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

    private actor ScriptedWebSocketConnector: CodexRealtimeWebSocketConnector {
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
    private final class StubPeerEngine: CodexRealtimePeerConnectionEngine {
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
        func pollAudioLevels() async -> CodexRealtimeAudioLevels { CodexRealtimeAudioLevels(inputLevel: 0.1, outputLevel: 0.2) }
        func close() { closeCount += 1 }
    }

    @MainActor
    private final class StubDelegationExecutor: CodexRealtimeDelegationExecuting {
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

    private final class StubSpeechBackend: DesktopSpeechBackend {
        var requests: [DesktopSpeechRequest] = []
        var stopCount = 0

        func voices() async -> [DesktopSpeechVoice] {
            [DesktopSpeechVoice(id: "com.apple.voice.zh", name: "Tingting", language: "zh-CN")]
        }

        func speak(
            _ request: DesktopSpeechRequest,
            completion: @escaping @MainActor @Sendable (UUID, DesktopSpeechCompletion) -> Void
        ) throws {
            requests.append(request)
            Task { @MainActor in
                completion(request.id, .finished)
            }
        }

        func stop() { stopCount += 1 }
    }

    private final class StubCloudTTSSynthesizer: CloudTTSSynthesizing, @unchecked Sendable {
        private let lock = NSLock()
        private var shouldFail: Bool
        private var seenTexts: [String] = []

        init(shouldFail: Bool = false) {
            self.shouldFail = shouldFail
        }

        func recordedTexts() -> [String] { lock.withLock { seenTexts } }

        func synthesize(
            text: String,
            profile: TtsEngineProfile,
            apiKey: String?,
            resolvedBaseUrl: String
        ) async throws -> CloudTTSAudioChunk {
            let fail = lock.withLock { () -> Bool in
                seenTexts.append(text)
                return shouldFail
            }
            if fail {
                throw CloudTTSError.httpError(statusCode: 503, message: "Service Unavailable")
            }
            return CloudTTSAudioChunk(data: Data([0x49, 0x44, 0x33, 0x03]), formatHint: "mp3")
        }
    }

    @MainActor
    private final class StubPlaybackBackend: StreamingAudioPlaybackBackend {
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
    private struct StubPermissionChecker: DesktopVoiceCallPermissionChecking {
        let granted: Bool
        let message: String?
        let needsSettings: Bool

        func ensurePermissions(requireSpeechRecognition: Bool) async -> (granted: Bool, message: String?, needsSettings: Bool) {
            (granted, message, needsSettings)
        }

        func openSystemSettings() {}
    }

    @MainActor
    private final class StubAudioPipeline: DesktopVoiceAudioPipelineControlling {
        var currentRoute: VoiceAudioRoute = .headphones
        var supportsAutomaticBargeIn: Bool = true
        var isMuted: Bool = false
        var onAudioBuffer: ((AVAudioPCMBuffer) -> Void)?
        var onInputLevelChanged: ((Float) -> Void)?
        var onSpeechActivityChanged: ((Bool) -> Void)?
        var onBargeInDetected: (() -> Void)?
        var onRouteChanged: ((VoiceAudioRoute) -> Void)?
        var started = false

        func start() async throws { started = true }
        func stop() { started = false }
        func setMuted(_ muted: Bool) { isMuted = muted }
        func setAgentSpeaking(_ speaking: Bool, allowAutoBargeIn: Bool) {}
        func playReadyCue() {}
        func playSubtleThinkingCue() {}
    }

    @MainActor
    private final class StubASRService: VoiceASRServiceProtocol {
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
    private final class StubCascadedTransport: VoiceCallTransport {
        let transportName = "stub-cascaded"
        var callbacks: VoiceCallTransportCallbacks?
        var submittedTexts: [String] = []
        var cancelCount = 0

        func attach(callbacks: VoiceCallTransportCallbacks) { self.callbacks = callbacks }
        func submitUserUtterance(_ text: String) async throws { submittedTexts.append(text) }
        func cancelCurrentTurn() { cancelCount += 1 }
        func stop() { callbacks = nil }
    }

    // MARK: - 1. Step 1 Wire Protocol: URL, Headers, Body, Empty Account ID Rejection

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
        XCTAssertEqual(session["model"] as? String, "gpt-live-1.1-codex")
        XCTAssertEqual(session["instructions"] as? String, "你是 Amber。")
        XCTAssertNil(session["audio"], "Must omit session.audio for quicksilver=v2")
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

    func testCloudTTSProfileUsesKeychainOnlyAndFallsBackToSystemOnCloudError() async throws {
        let suiteName = "amber.mac.voice.tts.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        let voiceSecrets = DesktopMemoryVoiceSecretStore()
        let settings = makeSettings(defaults: defaults, voiceSecrets: voiceSecrets)

        let profile = TtsEngineProfile(
            id: "cloud-openai-tts",
            name: "OpenAI 语音",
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
        let saved = settings.upsertTtsProfile(profile, apiKey: "sk-super-secret-tts-key", activate: true)
        XCTAssertNotNil(saved)
        XCTAssertEqual(settings.activeTtsProfile().id, "cloud-openai-tts")
        XCTAssertEqual(settings.resolvedTtsApiKey(for: try XCTUnwrap(saved)), "sk-super-secret-tts-key")

        // Verify raw API key NEVER leaks into UserDefaults.
        let storedBlob = defaults.data(forKey: DesktopSettings.voiceSettingsDefaultsKey)
        let blobString = storedBlob.flatMap { String(data: $0, encoding: .utf8) } ?? ""
        XCTAssertFalse(blobString.contains("sk-super-secret-tts-key"))

        // Verify cloud failure falls back transparently to system speech backend.
        let systemBackend = StubSpeechBackend()
        let failingSynth = StubCloudTTSSynthesizer(shouldFail: true)
        let playbackBackend = StubPlaybackBackend()
        let cloudPlayer = StreamingAudioPlayer(synthesizer: failingSynth, backend: playbackBackend, maxPrefetch: 2)
        let player = DesktopSpeechPlayer(settings: settings, backend: systemBackend, cloudPlayer: cloudPlayer)

        XCTAssertTrue(player.speak(text: "你好世界。这是第二句测试。", messageID: UUID()))
        for _ in 0..<50 {
            if !systemBackend.requests.isEmpty && player.fallbackNotice != nil { break }
            try await Task.sleep(for: .milliseconds(20))
        }

        XCTAssertFalse(failingSynth.recordedTexts().isEmpty)
        XCTAssertFalse(systemBackend.requests.isEmpty, "Cloud TTS error must fall back to system speech backend")
        XCTAssertNotNil(player.fallbackNotice)
    }

    @MainActor
    private final class StubTextProvider: DesktopTextProvider {
        var completesImmediately = true
        func start(
            configuration: DesktopProviderConfiguration,
            apiKey: String,
            messages: [DesktopMessage],
            responseID: UUID
        ) throws -> DesktopGeneration {
            let gen = DesktopGeneration()
            if completesImmediately { gen.yield(.complete) }
            return gen
        }
    }

    // MARK: - 9. Phase 2 Voice Call State Machine, Stop vs Backchannel, Spoken Prompt Injection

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

        // Before call starts: spoken prompt must NOT be injected.
        let beforeMessages = try workspace.requestMessages(
            [DesktopMessage(role: .user, text: "你好")],
            conversationID: convID,
            configuration: try XCTUnwrap(settings.selectedProvider)
        )
        XCTAssertFalse(beforeMessages.first?.text.contains(VoiceCallPromptPolicy.spokenStylePrompt) ?? false)

        await session.startCall(workspace: workspace)
        XCTAssertEqual(session.phase, .listening)
        XCTAssertTrue(pipeline.started)

        // During active call: spoken prompt IS injected for this conversation.
        let duringMessages = try workspace.requestMessages(
            [DesktopMessage(role: .user, text: "你好")],
            conversationID: convID,
            configuration: try XCTUnwrap(settings.selectedProvider)
        )
        XCTAssertTrue(duringMessages.first?.text.contains(VoiceCallPromptPolicy.spokenStylePrompt) ?? false)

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
        XCTAssertFalse(afterMessages.first?.text.contains(VoiceCallPromptPolicy.spokenStylePrompt) ?? false)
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
    private final class ControlledDelegationExecutor: CodexRealtimeDelegationExecuting {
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

    // MARK: - 10. Realtime Transcript Incremental Merge Reproduction (Distinct/Empty Item IDs & Mismatched turn.done ID)

    func testRealtimeIncrementalUserTranscriptDeltasMergeIntoSingleMessage() async throws {
        let settings = makeSettings()
        let conversation = DesktopConversation(title: "转写增量合并复现")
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
            headerFields: ["Location": "https://chatgpt.com/backend-api/codex/realtime/calls/rtc_mac_merge"]
        )!
        let ws = FakeWebSocketConnection()
        let client = CodexRealtimeSignalingClient(
            credentialProvider: StubCredentialProvider(result: .success(creds)),
            httpTransport: StubHTTPTransport(responses: [(Data("v=0\r\no=- 1 1 IN IP4 127.0.0.1\r\ns=-\r\nt=0 0\r\n".utf8), okResponse)]),
            webSocketConnector: ScriptedWebSocketConnector(outcomes: [.success(ws)])
        )
        let controlled = ControlledDelegationExecutor()
        let transport = DesktopCodexRealtimeVoiceTransport(
            signalingClient: client,
            peerEngine: StubPeerEngine(),
            delegationExecutor: controlled,
            instructions: "测试"
        )
        let session = DesktopVoiceCallSession(
            permissionChecker: StubPermissionChecker(granted: true, message: nil, needsSettings: false),
            audioPipeline: StubAudioPipeline(),
            speechPlayer: DesktopSpeechPlayer(settings: settings, backend: StubSpeechBackend()),
            transportFactory: { transport }
        )

        await session.startCall(workspace: workspace)
        XCTAssertEqual(session.phase, .listening)

        // Case A: Per-character input_transcript.added with distinct/missing item IDs + turn.done with different turn ID & empty transcript.
        ws.pushIncoming(#"{"type":"input_transcript.added","item":{"id":"u_1","text":"我"}}"#)
        ws.pushIncoming(#"{"type":"input_transcript.added","item":{"id":"u_2","text":"到"}}"#)
        ws.pushIncoming(#"{"type":"input_transcript.added","item":{"id":"u_3","text":"家"}}"#)
        ws.pushIncoming(#"{"type":"input_transcript.added","text":"了"}"#)
        for _ in 0..<50 where session.liveUserTranscript.count < 4 {
            try await Task.sleep(for: .milliseconds(15))
        }
        XCTAssertEqual(session.liveUserTranscript, "我到家了")

        ws.pushIncoming(#"{"type":"turn.done","turn":{"id":"turn_u_final","role":"user","transcript":""}}"#)
        for _ in 0..<50 {
            let users = (workspace.conversations.first(where: { $0.id == convID })?.messages ?? []).filter { $0.role == .user }
            if !users.isEmpty { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        let userAfterTurn1 = (workspace.conversations.first(where: { $0.id == convID })?.messages ?? []).filter { $0.role == .user }
        XCTAssertEqual(userAfterTurn1.map(\.text), ["我到家了"])

        // Case B: Distinct item IDs on output_transcript.added + turn.done(assistant) with mismatched turn ID & empty transcript.
        ws.pushIncoming(#"{"type":"output_transcript.added","item":{"id":"a_1","text":"欢迎"}}"#)
        ws.pushIncoming(#"{"type":"output_transcript.added","item":{"id":"a_2","text":"回家"}}"#)
        ws.pushIncoming(#"{"type":"turn.done","turn":{"id":"turn_a_final","role":"assistant","transcript":""}}"#)
        for _ in 0..<50 {
            let assistants = (workspace.conversations.first(where: { $0.id == convID })?.messages ?? []).filter { $0.role == .assistant }
            if !assistants.isEmpty { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        let assistantAfterTurn1 = (workspace.conversations.first(where: { $0.id == convID })?.messages ?? []).filter { $0.role == .assistant }
        XCTAssertEqual(assistantAfterTurn1.map(\.text), ["欢迎回家"])

        // Case C: Delegation starts mid-deltas (distinct item IDs), then turn.done(user) arrives with different turn ID -> must update in-place, no duplicate!
        ws.pushIncoming(#"{"type":"input_transcript.added","item":{"id":"u_10","text":"查一下"}}"#)
        ws.pushIncoming(#"{"type":"input_transcript.added","item":{"id":"u_11","text":"日程"}}"#)
        ws.pushIncoming(#"{"type":"delegation.created","item":{"id":"del_merge_1","type":"delegation","target":"client","content":[{"type":"input_text","text":"查一下日程"}]}}"#)
        for _ in 0..<50 where !controlled.isWaiting {
            try await Task.sleep(for: .milliseconds(15))
        }
        ws.pushIncoming(#"{"type":"turn.done","turn":{"id":"turn_u_del","role":"user","transcript":"查一下日程"}}"#)
        try await Task.sleep(for: .milliseconds(40))
        let usersAfterDelegation = (workspace.conversations.first(where: { $0.id == convID })?.messages ?? []).filter { $0.role == .user && !$0.isHiddenFromTimeline }
        XCTAssertEqual(usersAfterDelegation.map(\.text), ["我到家了", "查一下日程"])

        controlled.complete(with: CodexRealtimeDelegationOutcome(text: "今天无会议。", producedVisibleTimelineReply: false))
        session.endCall()

        // Case D: Unfinished deltas when hanging up flush as 1 single merged user message, never N 1-char bubbles.
        let ws2 = FakeWebSocketConnection()
        let client2 = CodexRealtimeSignalingClient(
            credentialProvider: StubCredentialProvider(result: .success(creds)),
            httpTransport: StubHTTPTransport(responses: [(Data("v=0\r\no=- 1 1 IN IP4 127.0.0.1\r\ns=-\r\nt=0 0\r\n".utf8), okResponse)]),
            webSocketConnector: ScriptedWebSocketConnector(outcomes: [.success(ws2)])
        )
        let transport2 = DesktopCodexRealtimeVoiceTransport(
            signalingClient: client2,
            peerEngine: StubPeerEngine(),
            delegationExecutor: ControlledDelegationExecutor(),
            instructions: "测试"
        )
        let conv2 = DesktopConversation(title: "挂断合并测试")
        let workspace2 = DesktopWorkspace(
            settings: settings,
            storage: DesktopMemoryConversationStorage([conv2]),
            provider: StubTextProvider(),
            initialConversations: [conv2]
        )
        let conv2ID = try XCTUnwrap(workspace2.selectedID)
        let session2 = DesktopVoiceCallSession(
            permissionChecker: StubPermissionChecker(granted: true, message: nil, needsSettings: false),
            audioPipeline: StubAudioPipeline(),
            speechPlayer: DesktopSpeechPlayer(settings: settings, backend: StubSpeechBackend()),
            transportFactory: { transport2 }
        )
        await session2.startCall(workspace: workspace2)
        // No user.done arrives for this exchange; the next input must start a fresh turn.
        ws2.pushIncoming(#"{"type":"input_transcript.added","text":"到家"}"#)
        ws2.pushIncoming(#"{"type":"turn.done","turn":{"id":"again_a1","role":"assistant","transcript":"欢迎回来"}}"#)
        for (idx, ch) in ["进", "屋", "了", "好", "再", "见"].enumerated() {
            ws2.pushIncoming(#"{"type":"input_transcript.added","item":{"id":"frag_\#(idx)","text":"\#(ch)"}}"#)
        }
        for _ in 0..<50 where session2.liveUserTranscript != "进屋了好再见" {
            try await Task.sleep(for: .milliseconds(15))
        }
        session2.endCall()
        let flushedUsers = (workspace2.conversations.first(where: { $0.id == conv2ID })?.messages ?? []).filter { $0.role == .user }
        XCTAssertEqual(flushedUsers.map(\.text), ["到家", "进屋了好再见"])
    }

    // MARK: - 11. Voice Call Card Roll-up, Delegation Reply Bubble, Detail Entries, Context & Reconnect

    func testMacAndIOSCallCardsShareMetadataAndLegacyMacCardsStillOpen() throws {
        func card(kind: String, previewKey: String, speakerKey: String) throws -> DesktopMessage {
            let preview = try JSONSerialization.data(withJSONObject: [[speakerKey: "user", "text": "你好"]])
            let metadata = ["amber.voice_call_id": "shared-call", "amber.voice_call_kind": kind,
                            "amber.voice_call_duration_seconds": "12", "amber.voice_call_turn_count": "1",
                            previewKey: String(decoding: preview, as: UTF8.self)]
            let json = try JSONSerialization.data(withJSONObject: ["parts": [["type": "text", "metadata": metadata]]])
            return DesktopMessage(role: .assistant, text: "📞 语音通话 · 00:12", canonicalJSON: String(decoding: json, as: UTF8.self))
        }

        let ios = try card(kind: "summary_card", previewKey: "amber.voice_call_preview_lines", speakerKey: "speaker")
        let legacy = try card(kind: "summary", previewKey: "amber.voice_call_preview", speakerKey: "role")
        let summary = try XCTUnwrap(ios.voiceCallSummary)
        XCTAssertEqual(legacy.voiceCallSummary, summary)
        XCTAssertEqual(summary.previewLines, [DesktopVoiceCallPreviewLine(role: .user, text: "你好")])
        let written = DesktopMessage.voiceCallSummaryMessage(summary: summary)
        let data = Data(try XCTUnwrap(written.canonicalJSON).utf8)
        let root = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let parts = try XCTUnwrap(root["parts"] as? [[String: Any]])
        let metadata = try XCTUnwrap(parts.first?["metadata"] as? [String: String])
        XCTAssertEqual(metadata["amber.voice_call_kind"], "summary_card")
        let preview = Data(try XCTUnwrap(metadata["amber.voice_call_preview_lines"]).utf8)
        XCTAssertEqual(try JSONSerialization.jsonObject(with: preview) as? [[String: String]], [["speaker": "user", "text": "你好"]])
    }

    func testReplacingCanonicalJSONUpdatesVoiceCallVisibility() throws {
        var message = DesktopMessage(role: .assistant, text: "你好")
        message.markVoiceCallTranscript(callID: "call-a")
        XCTAssertEqual(message.voiceCallTranscriptID, "call-a")
        let saved = try JSONEncoder().encode(message)
        message = try JSONDecoder().decode(DesktopMessage.self, from: saved)
        XCTAssertEqual(message.voiceCallTranscriptID, "call-a")
        message.canonicalJSON = #"{"parts":[{"type":"text","text":"amber.voice_call_id"}]}"#
        XCTAssertFalse(message.isVoiceCallTranscript)
        message.canonicalJSON = nil
        XCTAssertNil(message.voiceCallSummary)
    }

    func testVoiceCallCardRollsUpMultiTurnTranscriptsPreservesDelegationAndContext() async throws {
        let settings = makeSettings()
        let legacyUser = DesktopMessage(role: .user, text: "历史旧气泡保持不动")
        let conversation = DesktopConversation(title: "通话卡片验收", messages: [legacyUser])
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
            headerFields: ["Location": "https://chatgpt.com/backend-api/codex/realtime/calls/rtc_mac_card_1"]
        )!
        let ws = FakeWebSocketConnection()
        let client = CodexRealtimeSignalingClient(
            credentialProvider: StubCredentialProvider(result: .success(creds)),
            httpTransport: StubHTTPTransport(responses: [(Data("v=0\r\no=- 1 1 IN IP4 127.0.0.1\r\ns=-\r\nt=0 0\r\n".utf8), okResponse)]),
            webSocketConnector: ScriptedWebSocketConnector(outcomes: [.success(ws)])
        )
        let controlled = ControlledDelegationExecutor()
        let transport = DesktopCodexRealtimeVoiceTransport(
            signalingClient: client,
            peerEngine: StubPeerEngine(),
            delegationExecutor: controlled,
            instructions: "测试"
        )
        let session = DesktopVoiceCallSession(
            permissionChecker: StubPermissionChecker(granted: true, message: nil, needsSettings: false),
            audioPipeline: StubAudioPipeline(),
            speechPlayer: DesktopSpeechPlayer(settings: settings, backend: StubSpeechBackend()),
            transportFactory: { transport }
        )

        await session.startCall(workspace: workspace)
        session.elapsedSeconds = 85

        // Turn 1: Ordinary spoken exchange (long text to verify preview truncation vs full detail)
        let longTurn1User = "我刚到家准备整理一下今天开会记下来的五个重点事项，另外晚上还想顺便确认一下明早的航班时间"
        ws.pushIncoming(#"{"type":"input_transcript.added","item":{"id":"c1_u1","text":"我刚到家"}}"#)
        ws.pushIncoming(#"{"type":"output_transcript.added","item":{"id":"a1","text":"欢迎回家"}}"#)
        ws.pushIncoming(#"{"type":"turn.done","turn":{"id":"c1_ta1","role":"assistant","transcript":"欢迎回家，你想先整理哪一项？"}}"#)
        ws.pushIncoming(#"{"type":"turn.done","turn":{"id":"c1_tu1","role":"user","transcript":"\#(longTurn1User)"}}"#)

        // Turn 2: Delegation producing a formal visible main-brain reply bubble
        ws.pushIncoming(#"{"type":"input_transcript.added","item":{"id":"c1_u2","text":"帮我查下终端状态"}}"#)
        ws.pushIncoming(#"{"type":"delegation.created","item":{"id":"del_card_1","type":"delegation","target":"client","content":[{"type":"input_text","text":"查看终端状态"}]}}"#)
        for _ in 0..<50 where !controlled.isWaiting {
            try await Task.sleep(for: .milliseconds(15))
        }
        ws.pushIncoming(#"{"type":"turn.done","turn":{"id":"c1_tu2","role":"user","transcript":"帮我查下终端状态"}}"#)
        // Simulate main-brain formal reply bubble (NOT tagged as voice transcript)
        if let idx = workspace.conversations.firstIndex(where: { $0.id == convID }) {
            var hiddenTrigger = DesktopMessage(role: .user, text: "查看终端状态")
            try hiddenTrigger.markVoiceDelegation(itemId: "del_card_1")
            let formalReply = DesktopMessage(role: .assistant, text: "【主脑正式回复】所有后台进程运行正常。")
            workspace.conversations[idx].messages.append(hiddenTrigger)
            workspace.conversations[idx].messages.append(formalReply)
        }
        controlled.complete(with: CodexRealtimeDelegationOutcome(text: "所有后台进程运行正常。", producedVisibleTimelineReply: true))
        for _ in 0..<50 where session.phase != .listening {
            try await Task.sleep(for: .milliseconds(15))
        }
        ws.pushIncoming(#"{"type":"turn.done","turn":{"id":"c1_sum","role":"assistant","transcript":"看过了，后台都正常。"}}"#)

        // Turn 3: Final spoken exchange
        ws.pushIncoming(#"{"type":"turn.done","turn":{"id":"c1_tu3","role":"user","transcript":"好，那先挂了再见"}}"#)
        ws.pushIncoming(#"{"type":"turn.done","turn":{"id":"c1_ta3","role":"assistant","transcript":"好的，早点休息，拜拜！"}}"#)
        for _ in 0..<50 {
            let msgs = workspace.conversations.first(where: { $0.id == convID })?.messages ?? []
            if msgs.contains(where: { $0.text == "好的，早点休息，拜拜！" }) { break }
            try await Task.sleep(for: .milliseconds(15))
        }

        session.endCall()

        let storedMessages = workspace.conversations.first(where: { $0.id == convID })?.messages ?? []
        let projectedRows = DesktopTranscriptTurnGrouping.projectRows(messages: storedMessages, hidesToolCalls: false).map(\.element)

        // Timeline must contain: legacy bubble + formal main-brain reply bubble + exactly 1 voice call card.
        // Spoken turns must NOT appear as flat bubbles.
        XCTAssertEqual(projectedRows.count, 3)
        XCTAssertEqual(projectedRows[0].text, "历史旧气泡保持不动")
        XCTAssertEqual(projectedRows[1].text, "【主脑正式回复】所有后台进程运行正常。")
        XCTAssertFalse(projectedRows[1].isVoiceCallSummary)
        XCTAssertFalse(projectedRows[1].isVoiceCallTranscript)

        let cardSummary = try XCTUnwrap(projectedRows[2].voiceCallSummary)
        XCTAssertEqual(cardSummary.durationSeconds, 85)
        XCTAssertEqual(cardSummary.turnCount, 3)
        XCTAssertEqual(cardSummary.previewLines.count, 2)
        XCTAssertEqual(cardSummary.previewLines[0].role, .user)
        XCTAssertTrue(cardSummary.previewLines[0].text.count <= 72)
        XCTAssertEqual(cardSummary.previewLines[1].role, .assistant)
        XCTAssertEqual(cardSummary.previewLines[1].text, "欢迎回家，你想先整理哪一项？")

        // Detail entries contain ALL spoken lines across all 3 turns in chronological order with full untruncated text.
        let detailEntries = DesktopVoiceCallCardModel.transcriptEntries(forCallID: cardSummary.callID, in: storedMessages)
        XCTAssertEqual(detailEntries.map(\.role), [.user, .assistant, .user, .assistant, .user, .assistant])
        XCTAssertEqual(detailEntries.map(\.text), [
            longTurn1User,
            "欢迎回家，你想先整理哪一项？",
            "帮我查下终端状态",
            "看过了，后台都正常。",
            "好，那先挂了再见",
            "好的，早点休息，拜拜！"
        ])

        // Follow-up text conversation context must still include spoken transcripts and omit synthetic summary marker.
        let followupHistory = storedMessages + [DesktopMessage(role: .user, text: "刚才我电话里说的第一件事是什么？")]
        let llmMessages = try workspace.requestMessages(
            followupHistory,
            conversationID: convID,
            configuration: try XCTUnwrap(settings.selectedProvider)
        )
        XCTAssertTrue(llmMessages.contains { $0.role == .user && $0.text == longTurn1User })
        XCTAssertTrue(llmMessages.contains { $0.role == .assistant && $0.text == "看过了，后台都正常。" })
        XCTAssertTrue(llmMessages.contains { $0.role == .assistant && $0.text == "好的，早点休息，拜拜！" })
        XCTAssertFalse(llmMessages.contains { $0.isVoiceCallSummary })

        let nextCallInitialItems = DesktopCodexRealtimePromptBuilder.buildInitialItems(from: storedMessages)
        XCTAssertTrue(nextCallInitialItems.contains { $0.text == "好，那先挂了再见" })
        XCTAssertFalse(nextCallInitialItems.contains { $0.text.contains("语音通话 ·") })
    }

    func testVoiceCallReconnectMergesIntoSameSummaryCard() async throws {
        let settings = makeSettings()
        let conversation = DesktopConversation(title: "断线重连同卡测试")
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
            headerFields: ["Location": "https://chatgpt.com/backend-api/codex/realtime/calls/rtc_mac_reconn"]
        )!

        var wsQueue = [FakeWebSocketConnection(), FakeWebSocketConnection()]
        var peerQueue = [StubPeerEngine(), StubPeerEngine()]
        var createdIdx = 0

        let session = DesktopVoiceCallSession(
            permissionChecker: StubPermissionChecker(granted: true, message: nil, needsSettings: false),
            audioPipeline: StubAudioPipeline(),
            speechPlayer: DesktopSpeechPlayer(settings: settings, backend: StubSpeechBackend()),
            transportFactory: {
                let idx = createdIdx
                createdIdx += 1
                let client = CodexRealtimeSignalingClient(
                    credentialProvider: StubCredentialProvider(result: .success(creds)),
                    httpTransport: StubHTTPTransport(responses: [(Data("v=0\r\no=- 1 1 IN IP4 127.0.0.1\r\ns=-\r\nt=0 0\r\n".utf8), okResponse)]),
                    webSocketConnector: ScriptedWebSocketConnector(outcomes: [.success(wsQueue[idx])])
                )
                return DesktopCodexRealtimeVoiceTransport(
                    signalingClient: client,
                    peerEngine: peerQueue[idx],
                    delegationExecutor: ControlledDelegationExecutor(),
                    instructions: "测试"
                )
            }
        )

        // First leg of call
        await session.startCall(workspace: workspace)
        session.elapsedSeconds = 20
        wsQueue[0].pushIncoming(#"{"type":"turn.done","turn":{"id":"r1_u1","role":"user","transcript":"断线前第一句"}}"#)
        wsQueue[0].pushIncoming(#"{"type":"turn.done","turn":{"id":"r1_a1","role":"assistant","transcript":"收到第一句"}}"#)
        for _ in 0..<50 {
            let msgs = workspace.conversations.first(where: { $0.id == convID })?.messages ?? []
            if msgs.contains(where: { $0.text == "收到第一句" }) { break }
            try await Task.sleep(for: .milliseconds(15))
        }

        // Unexpected disconnect
        peerQueue[0].onConnectionLost?("网络连接已断开")
        XCTAssertEqual(session.phase, .failed)
        let disconnectedRows = DesktopTranscriptTurnGrouping.projectRows(
            messages: workspace.selectedConversation?.messages ?? [], hidesToolCalls: false
        )
        let disconnectedCard = try XCTUnwrap(disconnectedRows.first?.element.voiceCallSummary)

        // Reconnect via retryLastCall() -> must keep the same callID and single summary card
        await session.retryLastCall()
        XCTAssertEqual(session.phase, .listening)
        XCTAssertEqual(session.activeCallID, disconnectedCard.callID)
        XCTAssertTrue(DesktopTranscriptTurnGrouping.projectRows(
            messages: workspace.selectedConversation?.messages ?? [], hidesToolCalls: false,
            activeVoiceCallID: session.activeCallID
        ).isEmpty)
        session.elapsedSeconds += 15
        wsQueue[1].pushIncoming(#"{"type":"turn.done","turn":{"id":"r2_u2","role":"user","transcript":"重连后第二句"}}"#)
        wsQueue[1].pushIncoming(#"{"type":"turn.done","turn":{"id":"r2_a2","role":"assistant","transcript":"收到第二句"}}"#)
        for _ in 0..<50 {
            let msgs = workspace.conversations.first(where: { $0.id == convID })?.messages ?? []
            if msgs.contains(where: { $0.text == "收到第二句" }) { break }
            try await Task.sleep(for: .milliseconds(15))
        }

        session.endCall()

        let stored = workspace.conversations.first(where: { $0.id == convID })?.messages ?? []
        let projected = DesktopTranscriptTurnGrouping.projectRows(messages: stored, hidesToolCalls: false).map(\.element)
        let cards = projected.compactMap(\.voiceCallSummary)
        XCTAssertEqual(cards.count, 1, "Reconnected call must roll up into a single call card")
        let card = try XCTUnwrap(cards.first)
        XCTAssertEqual(card.durationSeconds, 35)
        XCTAssertEqual(card.turnCount, 2)

        let entries = DesktopVoiceCallCardModel.transcriptEntries(forCallID: card.callID, in: stored)
        XCTAssertEqual(entries.map(\.text), ["断线前第一句", "收到第一句", "重连后第二句", "收到第二句"])
    }

    #if !AMBER_MAC_PREVIEW
    func testVoiceCallTranscriptsAndSummaryCardSurviveKMPReload() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let storage = DesktopKMPConversationStorage(directory: directory)
        let callID = "call-kmp-roundtrip-1"

        let conversation = DesktopConversation(title: "KMP 通话卡片持久化")
        let savedInitial = try await storage.save(conversation)
        let workspace = DesktopWorkspace(
            settings: makeSettings(),
            storage: storage,
            provider: StubTextProvider(),
            initialConversations: [savedInitial]
        )
        let u1 = workspace.appendRealtimeVoiceTranscriptMessage(role: .user, text: "帮我", callID: callID, in: savedInitial.id)
        workspace.updateRealtimeVoiceTranscriptMessage(id: try XCTUnwrap(u1), text: "帮我记一下明天九点开会", in: savedInitial.id)
        workspace.appendRealtimeVoiceTranscriptMessage(role: .assistant, text: "好的，已经记下了。", callID: callID, in: savedInitial.id)
        workspace.appendVoiceCallSummaryMarker(callID: callID, durationSeconds: 42, turnCount: 1, in: savedInitial.id)
        await workspace.persistence?.value

        let loaded = try await DesktopKMPConversationStorage(directory: directory).load(savedInitial.id)
        let reloaded = try XCTUnwrap(loaded)
        let rows = DesktopTranscriptTurnGrouping.projectRows(messages: reloaded.messages, hidesToolCalls: false).map(\.element)
        XCTAssertEqual(rows.count, 1)
        let summary = try XCTUnwrap(rows.first?.voiceCallSummary)
        XCTAssertEqual(summary.callID, callID)
        XCTAssertEqual(summary.durationSeconds, 42)
        XCTAssertEqual(summary.turnCount, 1)
        XCTAssertEqual(summary.previewLines.map(\.text), ["帮我记一下明天九点开会", "好的，已经记下了。"])

        let entries = DesktopVoiceCallCardModel.transcriptEntries(forCallID: callID, in: reloaded.messages)
        XCTAssertEqual(entries.map(\.role), [.user, .assistant])
        XCTAssertEqual(entries.map(\.text), ["帮我记一下明天九点开会", "好的，已经记下了。"])
    }
    #endif
}
