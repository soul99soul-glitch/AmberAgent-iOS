import AVFoundation
import Foundation
import XCTest
@preconcurrency import Shared
@testable import iosApp

@MainActor
final class IOSCodexRealtimeVoiceTests: XCTestCase {

    override func tearDown() {
        IOSCodexAuthStore.clear(providerId: IOSCodexVoiceAuthSlot.providerId)
        VoiceCallRuntimeRegistry.shared.resetForTesting()
        super.tearDown()
    }

    // MARK: - Step 1: POST realtime/calls Request Construction & 9 Official Voices

    func testCreateCallURLAndRequestMatchCodexRealtimeV3WireSpec() throws {
        let creds = CodexRealtimeCredentials(
            accessToken: "secret-access-token-do-not-log",
            accountId: "acct_123456",
            providerId: "codex-provider-1"
        )
        let sessionId = "11111111-2222-3333-4444-555555555555"
        let offerSDP = "v=0\r\no=- 1 2 IN IP4 127.0.0.1\r\ns=-\r\nt=0 0\r\n"
        let initialItems = [
            CodexRealtimeInitialItem(role: .user, text: "昨天我们聊到东京行程"),
            CodexRealtimeInitialItem(role: .assistant, text: "记得，你打算先去浅草寺。")
        ]

        let request = try CodexRealtimeWireProtocol.makeCreateCallRequest(
            offerSDP: offerSDP,
            voice: .juniper,
            instructions: "你是 Amber，用自然口语聊天。",
            initialItems: initialItems,
            credentials: creds,
            sessionId: sessionId
        )

        XCTAssertEqual(request.httpMethod, "POST")
        let url = try XCTUnwrap(request.url)
        let comps = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
        XCTAssertEqual(comps.scheme, "https")
        XCTAssertEqual(comps.host, "chatgpt.com")
        XCTAssertEqual(comps.path, "/backend-api/codex/realtime/calls")
        let queryMap = Dictionary(uniqueKeysWithValues: (comps.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        XCTAssertEqual(queryMap["intent"], "quicksilver")
        XCTAssertEqual(queryMap["architecture"], "avas")

        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer secret-access-token-do-not-log")
        XCTAssertEqual(request.value(forHTTPHeaderField: "ChatGPT-Account-Id"), "acct_123456")
        XCTAssertEqual(request.value(forHTTPHeaderField: "OpenAI-Alpha"), "quicksilver=v2")
        XCTAssertEqual(request.value(forHTTPHeaderField: "originator"), IOSCodexOAuthConstants.originator)
        XCTAssertEqual(request.value(forHTTPHeaderField: "x-session-id"), sessionId)
        XCTAssertEqual(request.value(forHTTPHeaderField: "session-id"), sessionId)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")

        let bodyData = try XCTUnwrap(request.httpBody)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: bodyData) as? [String: Any])
        XCTAssertEqual(body["sdp"] as? String, offerSDP)

        let session = try XCTUnwrap(body["session"] as? [String: Any])
        XCTAssertEqual(session["model"] as? String, "gpt-live-1.1-codex")
        XCTAssertEqual(session["instructions"] as? String, "你是 Amber，用自然口语聊天。")
        XCTAssertNil(session["audio"], "Frameless Bidi (quicksilver=v2) session payload must omit audio")
        let delegation = try XCTUnwrap(session["delegation"] as? [String: Any])
        XCTAssertEqual(delegation["type"] as? String, "client")
        XCTAssertEqual(delegation["ack_filler"] as? Bool, true)
        let items = try XCTUnwrap(session["initial_items"] as? [[String: Any]])
        XCTAssertEqual(items.count, 2)
        XCTAssertEqual(items[0]["role"] as? String, "user")
        XCTAssertEqual(items[1]["role"] as? String, "assistant")
    }

    func testAllNineOfficialVoicesAndSettingsBackwardCompatibility() throws {
        let expectedVoices = ["cove", "juniper", "maple", "spruce", "ember", "vale", "breeze", "arbor", "sol"]
        XCTAssertEqual(CodexRealtimeVoice.allCases.map(\.rawValue), expectedVoices)
        XCTAssertEqual(CodexRealtimeVoice.defaultVoice, .cove)

        // Legacy IOSVoiceSettings JSON (without callEngineMode / codexRealtimeVoice) must decode cleanly.
        let legacyJSON = """
        {
          "activeTtsProfileId": "system",
          "systemSpeechSpeed": 1.25,
          "profiles": [],
          "callInterruptMode": "auto",
          "asrMode": "on_device_preferred",
          "cloudAsrBaseUrl": "",
          "cloudAsrModel": "whisper-1",
          "showLiveTranscriptInCall": false
        }
        """
        let decoded = try JSONDecoder().decode(IOSVoiceSettings.self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(decoded.callEngineMode, .cascaded)
        XCTAssertEqual(decoded.codexRealtimeVoice, .cove)
        XCTAssertEqual(decoded.systemSpeechSpeed, 1.25, accuracy: 0.001)
        XCTAssertFalse(decoded.showLiveTranscriptInCall)
    }

    // MARK: - Answer SDP Unwrapping & RFC 4566 CRLF Normalization

    func testDecodeAnswerSDPHandlesRawCRLFMissingTrailingNewlineBareLFJSONObjectAndJSONString() throws {
        let expected = "v=0\r\no=- 1 2 IN IP4 127.0.0.1\r\ns=-\r\nt=0 0\r\n"

        // 1. Raw valid CRLF SDP with trailing CRLF
        XCTAssertEqual(
            try CodexRealtimeWireProtocol.decodeAnswerSDP(from: Data(expected.utf8)),
            expected
        )

        // 2. Raw SDP missing trailing CRLF and using bare LF + surrounding blank lines
        let bareLFNoTrailing = "\n  \nv=0\no=- 1 2 IN IP4 127.0.0.1\rs=-\nt=0 0"
        XCTAssertEqual(
            try CodexRealtimeWireProtocol.decodeAnswerSDP(from: Data(bareLFNoTrailing.utf8)),
            expected
        )

        // 3. JSON object {"sdp": "..."}
        let jsonDirectObj = #"{"sdp":"v=0\no=- 1 2 IN IP4 127.0.0.1\ns=-\nt=0 0"}"#
        XCTAssertEqual(
            try CodexRealtimeWireProtocol.decodeAnswerSDP(from: Data(jsonDirectObj.utf8)),
            expected
        )

        // 4. Nested JSON objects {"answer": {"sdp": "..."}} and {"data": {"sdp": "..."}}
        let jsonAnswerObj = #"{"answer":{"type":"answer","sdp":"v=0\r\no=- 1 2 IN IP4 127.0.0.1\r\ns=-\r\nt=0 0"}}"#
        XCTAssertEqual(
            try CodexRealtimeWireProtocol.decodeAnswerSDP(from: Data(jsonAnswerObj.utf8)),
            expected
        )
        let jsonDataObj = #"{"data":{"sdp":"v=0\r\no=- 1 2 IN IP4 127.0.0.1\r\ns=-\r\nt=0 0\r\n"}}"#
        XCTAssertEqual(
            try CodexRealtimeWireProtocol.decodeAnswerSDP(from: Data(jsonDataObj.utf8)),
            expected
        )

        // 5. JSON-encoded string "\"v=0\\r\\n...\""
        let jsonEncodedString = #""v=0\r\no=- 1 2 IN IP4 127.0.0.1\r\ns=-\r\nt=0 0""#
        XCTAssertEqual(
            try CodexRealtimeWireProtocol.decodeAnswerSDP(from: Data(jsonEncodedString.utf8)),
            expected
        )

        // 6. Invalid payloads must throw .invalidAnswerSDP
        let invalidPayloads = [
            "",
            "   \r\n  ",
            "hello v=0\r\no=- 1 2",
            "v=00\r\no=- 1 2\r\n",
            #"{"other":"v=0\r\n"}"#,
            #"{"sdp":"not-an-sdp v=0"}"#,
            #"{"sdp":123}"#,
            #""not-an-sdp v=0""#,
            #""unterminated"#,
            #"{"broken": "#
        ]
        for payload in invalidPayloads {
            XCTAssertThrowsError(
                try CodexRealtimeWireProtocol.decodeAnswerSDP(from: Data(payload.utf8)),
                "Expected invalidAnswerSDP for payload: \(payload)"
            ) { error in
                XCTAssertEqual(error as? CodexRealtimeError, .invalidAnswerSDP)
            }
        }
    }

    func testCreateCallUnwrapsJSONAnswerSDPAndPreservesTrailingCRLF() async throws {
        let creds = CodexRealtimeCredentials(accessToken: "tok_sdp", accountId: "acct_sdp", providerId: "codex-1")
        let jsonBody = #"{"sdp":"v=0\no=- 42 2 IN IP4 127.0.0.1\ns=-\nt=0 0"}"#
        let okResponse = HTTPURLResponse(
            url: CodexRealtimeWireProtocol.makeCreateCallURL(),
            statusCode: 201,
            httpVersion: "HTTP/1.1",
            headerFields: ["Location": "https://chatgpt.com/backend-api/codex/realtime/calls/rtc_sdp_001"]
        )!
        let client = CodexRealtimeSignalingClient(
            credentialProvider: StubCredentialProvider(result: .success(creds)),
            httpTransport: StubHTTPTransport(responses: [(Data(jsonBody.utf8), okResponse)])
        )

        let result = try await client.createCall(
            offerSDP: "v=0\r\no=- 1 1 IN IP4 127.0.0.1\r\ns=-\r\nt=0 0\r\n",
            instructions: "test"
        )
        XCTAssertEqual(result.callId, "rtc_sdp_001")
        XCTAssertEqual(result.answerSDP, "v=0\r\no=- 42 2 IN IP4 127.0.0.1\r\ns=-\r\nt=0 0\r\n")
        XCTAssertTrue(result.answerSDP.hasPrefix("v=0\r\n"))
        XCTAssertTrue(result.answerSDP.hasSuffix("\r\n"))
    }

    func testEscapedSDPPreviewEscapesControlCharactersAndTruncates() {
        let sample = "v=0\r\no=- 1 2 IN IP4 127.0.0.1\r\ns=-\r\nt=0 0\r\nm=audio 9 UDP/TLS/RTP/SAVPF 111\r\n"
        let preview = WebRTCPeerConnectionEngine.escapedSDPPreview(sample, maxLength: 20)
        XCTAssertEqual(preview, #"v=0\r\no=- 1 2 IN IP4 1"#)
        XCTAssertFalse(preview.contains("\r"))
        XCTAssertFalse(preview.contains("\n"))
    }

    // MARK: - Location Header call_id Extraction & Path Traversal Defense

    func testExtractCallIdSupportsRtcAndUuidAndRejectsPathTraversal() throws {
        XCTAssertEqual(
            try CodexRealtimeWireProtocol.extractCallId(
                fromLocationHeader: "https://chatgpt.com/backend-api/codex/realtime/calls/rtc_abc123_XYZ-9"
            ),
            "rtc_abc123_XYZ-9"
        )
        XCTAssertEqual(
            try CodexRealtimeWireProtocol.extractCallId(
                fromLocationHeader: "/v1/realtime/calls/550e8400-e29b-41d4-a716-446655440000?foo=bar"
            ),
            "550e8400-e29b-41d4-a716-446655440000"
        )
        XCTAssertEqual(
            try CodexRealtimeWireProtocol.extractCallId(fromLocationHeader: "/calls/rtc_trailing_slash/"),
            "rtc_trailing_slash"
        )

        let invalidLocations: [String?] = [
            nil,
            "",
            "   ",
            "https://chatgpt.com/backend-api/codex/realtime/calls/..",
            "https://chatgpt.com/backend-api/codex/realtime/calls/.",
            "/v1/realtime/calls/../rtc_abc123",
            "/v1/realtime/calls/rtc_abc123/..",
            "/v1/realtime/calls/%2e%2e/rtc_abc123",
            "/v1/realtime/calls/rtc_abc123%2f..%2fadmin",
            "/v1/realtime/calls/rtc_abc\\..\\123",
            "/v1/realtime/calls/not-a-valid-id",
            "/v1/realtime/calls/rtc_"
        ]

        for bad in invalidLocations {
            XCTAssertThrowsError(
                try CodexRealtimeWireProtocol.extractCallId(fromLocationHeader: bad),
                "Expected rejection for Location: \(bad ?? "nil")"
            )
        }
    }

    // MARK: - Step 2: Sideband URL Construction & 404 Backoff Retry [100ms, 300ms, 800ms]

    func testSidebandURLAnd404BackoffRetry() async throws {
        let sidebandURL = try CodexRealtimeWireProtocol.makeSidebandURL(callId: "rtc_test_001")
        XCTAssertEqual(sidebandURL.absoluteString, "wss://api.openai.com/v1/live/rtc_test_001")
        XCTAssertThrowsError(try CodexRealtimeWireProtocol.makeSidebandURL(callId: "../evil"))

        let sleepRecorder = SleepRecorder()
        let fakeConnector = ScriptedWebSocketConnector(outcomes: [
            .failure(CodexRealtimeWebSocketConnectError.httpStatus(404, "Not Found")),
            .failure(CodexRealtimeWebSocketConnectError.httpStatus(404, "Not Found")),
            .success(FakeWebSocketConnection())
        ])
        let creds = CodexRealtimeCredentials(accessToken: "tok_live", accountId: "acct_1", providerId: "p1")
        let client = CodexRealtimeSignalingClient(
            credentialProvider: StubCredentialProvider(result: .success(creds)),
            httpTransport: StubHTTPTransport(responses: []),
            webSocketConnector: fakeConnector,
            retryDelaysMs: [100, 300, 800],
            sleepFn: { ms in await sleepRecorder.record(ms) }
        )

        try await client.attachSideband(
            callId: "rtc_test_001",
            sessionId: "sess-1",
            credentials: creds,
            onEvent: { _ in },
            onDisconnect: { _ in }
        )

        let sleeps = await sleepRecorder.recorded()
        XCTAssertEqual(sleeps, [100, 300])
        let capturedRequests = await fakeConnector.capturedRequests()
        XCTAssertEqual(capturedRequests.count, 3)
        XCTAssertEqual(capturedRequests.first?.url?.absoluteString, "wss://api.openai.com/v1/live/rtc_test_001")
        XCTAssertEqual(capturedRequests.first?.value(forHTTPHeaderField: "Authorization"), "Bearer tok_live")
        XCTAssertEqual(capturedRequests.first?.value(forHTTPHeaderField: "ChatGPT-Account-Id"), "acct_1")
        XCTAssertEqual(capturedRequests.first?.value(forHTTPHeaderField: "OpenAI-Alpha"), "quicksilver=v2")
        XCTAssertEqual(capturedRequests.first?.value(forHTTPHeaderField: "originator"), IOSCodexOAuthConstants.originator)
        XCTAssertEqual(capturedRequests.first?.value(forHTTPHeaderField: "x-session-id"), "sess-1")
        XCTAssertEqual(capturedRequests.first?.value(forHTTPHeaderField: "session-id"), "sess-1")

        await client.closeGracefully()
    }

    func testSideband404ExhaustsAllThreeBackoffDelaysAndFailsCleanly() async {
        let sleepRecorder = SleepRecorder()
        let fakeConnector = ScriptedWebSocketConnector(outcomes: [
            .failure(CodexRealtimeWebSocketConnectError.httpStatus(404, "Not Found")),
            .failure(CodexRealtimeWebSocketConnectError.httpStatus(404, "Not Found")),
            .failure(CodexRealtimeWebSocketConnectError.httpStatus(404, "Not Found")),
            .failure(CodexRealtimeWebSocketConnectError.httpStatus(404, "Not Found"))
        ])
        let creds = CodexRealtimeCredentials(accessToken: "tok_live", accountId: nil, providerId: "p1")
        let client = CodexRealtimeSignalingClient(
            credentialProvider: StubCredentialProvider(result: .success(creds)),
            httpTransport: StubHTTPTransport(responses: []),
            webSocketConnector: fakeConnector,
            retryDelaysMs: [100, 300, 800],
            sleepFn: { ms in await sleepRecorder.record(ms) }
        )

        do {
            try await client.attachSideband(
                callId: "rtc_timeout_404",
                sessionId: "sess-2",
                credentials: creds,
                onEvent: { _ in },
                onDisconnect: { _ in }
            )
            XCTFail("Expected 404 exhaustion failure")
        } catch let error as CodexRealtimeError {
            guard case .sidebandConnectFailed(let code, _) = error else {
                return XCTFail("Unexpected error: \(error)")
            }
            XCTAssertEqual(code, 404)
        } catch {
            XCTFail("Unexpected error type: \(error)")
        }

        let sleeps = await sleepRecorder.recorded()
        XCTAssertEqual(sleeps, [100, 300, 800])
    }

    // MARK: - Step 3: Frameless Bidi 7 Event Types & 500-Byte UTF-8 Chinese Safe Chunking

    func testParseAllSevenFramelessBidiServerEvents() {
        XCTAssertEqual(
            CodexRealtimeWireProtocol.parseServerEvent(from: #"{"type":"session.started","session":{"id":"s_1"}}"#),
            .sessionStarted(sessionId: "s_1")
        )
        XCTAssertEqual(
            CodexRealtimeWireProtocol.parseServerEvent(from: #"{"type":"session.updated","session":{"id":"s_1"}}"#),
            .sessionUpdated(sessionId: "s_1")
        )
        XCTAssertEqual(
            CodexRealtimeWireProtocol.parseServerEvent(from: #"{"type":"input_transcript.added","item":{"id":"u1","text":"帮我查明天天气"}}"#),
            .inputTranscriptAdded(itemId: "u1", text: "帮我查明天天气")
        )
        XCTAssertEqual(
            CodexRealtimeWireProtocol.parseServerEvent(from: #"{"type":"output_transcript.added","item":{"id":"a1","text":"好的，我马上查一下"}}"#),
            .outputTranscriptAdded(itemId: "a1", text: "好的，我马上查一下")
        )
        XCTAssertEqual(
            CodexRealtimeWireProtocol.parseServerEvent(from: #"{"type":"turn.done","turn":{"id":"t1","role":"user","transcript":"帮我查明天北京天气"}}"#),
            .turnDone(role: .user, transcript: "帮我查明天北京天气", itemId: "t1")
        )
        XCTAssertEqual(
            CodexRealtimeWireProtocol.parseServerEvent(from: #"{"type":"turn.done","turn":{"id":"t2","role":"assistant","transcript":"明天北京晴，最高二十二度。"}}"#),
            .turnDone(role: .assistant, transcript: "明天北京晴，最高二十二度。", itemId: "t2")
        )
        XCTAssertEqual(
            CodexRealtimeWireProtocol.parseServerEvent(
                from: #"{"type":"delegation.created","item":{"id":"del_99","type":"delegation","target":"client","content":[{"type":"input_text","text":"查询明天北京天气并检查日程"}]}}"#
            ),
            .delegationCreated(itemId: "del_99", target: "client", prompt: "查询明天北京天气并检查日程")
        )
        // Non-client delegations must be safely ignored as unknown.
        XCTAssertEqual(
            CodexRealtimeWireProtocol.parseServerEvent(
                from: #"{"type":"delegation.created","item":{"id":"del_srv","type":"delegation","target":"server","content":[{"type":"input_text","text":"internal"}]}}"#
            ),
            .unknown(type: "delegation.created")
        )
        XCTAssertEqual(
            CodexRealtimeWireProtocol.parseServerEvent(
                from: #"{"type":"error","error":{"code":"rate_limit","message":"请求过于频繁"}}"#
            ),
            .error(code: "rate_limit", message: "请求过于频繁")
        )
    }

    func testUTF8FiveHundredByteChunkingPreservesChineseAndEmojiBoundaries() throws {
        // 300 Chinese characters (3 bytes each = 900 bytes) + mixed ASCII + 4-byte emoji + ZWJ family emoji.
        let sample = String(repeating: "你好世界测试中文边界😀👨‍👩‍👧‍👦", count: 35)
        XCTAssertGreaterThan(sample.utf8.count, 1000)

        let chunks = CodexRealtimeTextChunker.chunkUTF8(sample, maxBytes: 500)
        XCTAssertGreaterThanOrEqual(chunks.count, 3)
        for chunk in chunks {
            XCTAssertLessThanOrEqual(chunk.utf8.count, 500)
            XCTAssertFalse(chunk.isEmpty)
            // Must round-trip through valid UTF-8 data with zero replacement characters.
            let decoded = String(data: Data(chunk.utf8), encoding: .utf8)
            XCTAssertEqual(decoded, chunk)
        }
        XCTAssertEqual(chunks.joined(), sample)

        let payloads = CodexRealtimeWireProtocol.makeDelegationContextAppendPayloads(
            delegationItemId: "del_42",
            text: sample
        )
        XCTAssertEqual(payloads.count, chunks.count)
        var reassembled = ""
        for payload in payloads {
            let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any])
            XCTAssertEqual(obj["type"] as? String, "delegation.context_append")
            XCTAssertEqual(obj["delegation_item_id"] as? String, "del_42")
            let chunkText = try XCTUnwrap(obj["text"] as? String)
            XCTAssertLessThanOrEqual(chunkText.utf8.count, 500)
            reassembled.append(chunkText)
        }
        XCTAssertEqual(reassembled, sample)
    }

    // MARK: - End-to-End Transport: Direct VPN Retry + Delegation Loop + Timeline Sync + Close

    func testTransportRetriesDirectOnWebRTCFailureAndCompletesDelegationRoundTrip() async throws {
        let sharedSettings = makeIsolatedSettingsStore()
        let vm = ChatViewModel(settingsStore: SettingsStore(userDefaults: sharedSettings.defaults), sharedSettings: sharedSettings)

        let creds = CodexRealtimeCredentials(accessToken: "tok_secret_123", accountId: "acct_xyz", providerId: "codex-1")
        let answerSDP = "v=0\r\no=- 9 9 IN IP4 127.0.0.1\r\ns=-\r\nt=0 0\r\n"
        let okResponse = HTTPURLResponse(
            url: CodexRealtimeWireProtocol.makeCreateCallURL(),
            statusCode: 201,
            httpVersion: "HTTP/1.1",
            headerFields: ["Location": "https://chatgpt.com/backend-api/codex/realtime/calls/rtc_call_777"]
        )!
        let httpTransport = StubHTTPTransport(responses: [
            (Data(answerSDP.utf8), okResponse),
            (Data(answerSDP.utf8), okResponse)
        ])
        let fakeSocket = FakeWebSocketConnection()
        let wsConnector = ScriptedWebSocketConnector(outcomes: [.success(fakeSocket)])
        let signalingClient = CodexRealtimeSignalingClient(
            credentialProvider: StubCredentialProvider(result: .success(creds)),
            httpTransport: httpTransport,
            webSocketConnector: wsConnector
        )

        // First connect (direct: false) fails with WebRTC timeout; second (direct: true) succeeds.
        let peerEngine = StubRealtimePeerEngine(failFirstDirectFalse: true)
        let longBrainResult = String(repeating: "已核实北京明天晴转多云二十二度，下午三点有产品评审会。", count: 14)
        let delegationExecutor = StubDelegationExecutor(resultText: longBrainResult)

        let transport = CodexRealtimeVoiceTransport(
            signalingClient: signalingClient,
            peerEngine: peerEngine,
            delegationExecutor: delegationExecutor,
            voice: .cove,
            instructions: "测试通话人设"
        )

        let permissionChecker = StubRealtimePermissionChecker(granted: true)
        let audioPipeline = UnusedAudioPipelineSpy()
        let session = VoiceCallSession(
            permissionChecker: permissionChecker,
            audioPipeline: audioPipeline,
            ttsPlayer: IOSTTSPlayer(),
            transportFactory: { transport }
        )

        await session.startCall(viewModel: vm, sharedSettings: sharedSettings)

        // WebRTC mode skips local audioPipeline and does not require Speech Recognition permission.
        XCTAssertEqual(session.phase, .listening)
        XCTAssertFalse(audioPipeline.started)
        XCTAssertEqual(permissionChecker.lastRequireSpeechRecognition, false)
        // Direct retry happened: [false, true]
        XCTAssertEqual(peerEngine.connectDirectFlags, [false, true])

        // 1. User speaks -> input_transcript.added + turn.done(user) synced to TalkBar & main timeline
        fakeSocket.pushIncoming(#"{"type":"input_transcript.added","item":{"id":"u1","text":"帮我查北京天气和下午日程"}}"#)
        try await waitUntil { session.phase == .hearing && session.liveUserTranscript.contains("北京天气") }

        fakeSocket.pushIncoming(#"{"type":"turn.done","turn":{"id":"u1","role":"user","transcript":"帮我查北京天气和下午日程"}}"#)
        try await waitUntil {
            vm.messages.contains { msg in
                msg.role == .user && msg.toText() == "帮我查北京天气和下午日程"
            }
        }

        // 2. Model triggers client delegation -> Amber main brain executes -> chunked delegation.context_append sent back
        fakeSocket.pushIncoming(
            #"{"type":"delegation.created","item":{"id":"del_weather_1","type":"delegation","target":"client","content":[{"type":"input_text","text":"查询北京明天天气和下午日程"}]}}"#
        )
        try await waitUntil {
            delegationExecutor.receivedPrompts == ["查询北京明天天气和下午日程"]
                && fakeSocket.sentPayloads().count >= 2
        }

        let sentDelegationPayloads = fakeSocket.sentPayloads()
        var reassembledResult = ""
        for raw in sentDelegationPayloads {
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any])
            XCTAssertEqual(json["type"] as? String, "delegation.context_append")
            XCTAssertEqual(json["delegation_item_id"] as? String, "del_weather_1")
            let text = try XCTUnwrap(json["text"] as? String)
            XCTAssertLessThanOrEqual(text.utf8.count, 500)
            reassembledResult.append(text)
        }
        XCTAssertEqual(reassembledResult, longBrainResult)

        // 3. Model speaks answer -> output_transcript.added + turn.done(assistant) synced to timeline
        fakeSocket.pushIncoming(#"{"type":"output_transcript.added","item":{"id":"a1","text":"明天北京晴转多云，下午三点有产品评审。"}}"#)
        try await waitUntil { session.phase == .speaking && session.liveAgentCaption.contains("产品评审") }

        fakeSocket.pushIncoming(#"{"type":"turn.done","turn":{"id":"a1","role":"assistant","transcript":"明天北京晴转多云，下午三点有产品评审。"}}"#)
        try await waitUntil {
            session.phase == .listening && vm.messages.contains { msg in
                msg.role == .assistant && msg.toText() == "明天北京晴转多云，下午三点有产品评审。"
            }
        }

        // 4. Mute & remote volume controls propagate cleanly to WebRTC engine
        session.toggleMute()
        XCTAssertTrue(peerEngine.isMuted)
        session.setRemoteVolume(0.0)
        XCTAssertEqual(peerEngine.remoteVolume, 0.0, accuracy: 0.001)

        // 5. End call closes WebRTC engine, sends session.close, and writes call summary
        session.elapsedSeconds = 42
        session.endCall()
        XCTAssertTrue(peerEngine.closed)
        try await waitUntil {
            fakeSocket.sentPayloads().contains { $0.contains("\"session.close\"") }
        }
        XCTAssertEqual((vm.messages.last?.parts.first as? UIMessagePart.Text)?.text, "📞 语音通话 · 00:42")
    }

    // MARK: - Honest Error When ChatGPT / Codex Subscription Is Not Signed In

    func testUnauthenticatedCodexRealtimeModeFailsHonestlyWithoutLeakingSecrets() async {
        IOSCodexAuthStore.clear(providerId: IOSCodexVoiceAuthSlot.providerId)
        let sharedSettings = makeIsolatedSettingsStore()
        var voicePrefs = sharedSettings.voiceSettings
        voicePrefs.callEngineMode = .codexRealtime
        sharedSettings.voiceSettings = voicePrefs

        let vm = ChatViewModel(settingsStore: SettingsStore(userDefaults: sharedSettings.defaults), sharedSettings: sharedSettings)
        let permissionChecker = StubRealtimePermissionChecker(granted: true)
        let audioPipeline = UnusedAudioPipelineSpy()

        let credentialProvider = IOSCodexRealtimeCredentialProvider(settingsStore: sharedSettings)
        let signalingClient = CodexRealtimeSignalingClient(credentialProvider: credentialProvider)
        let peerEngine = StubRealtimePeerEngine(failFirstDirectFalse: false)
        let delegationExecutor = StubDelegationExecutor(resultText: "")
        let transport = CodexRealtimeVoiceTransport(
            signalingClient: signalingClient,
            peerEngine: peerEngine,
            delegationExecutor: delegationExecutor,
            voice: .cove,
            instructions: "test"
        )

        let session = VoiceCallSession(
            permissionChecker: permissionChecker,
            audioPipeline: audioPipeline,
            ttsPlayer: IOSTTSPlayer(),
            transportFactory: { transport }
        )

        await session.startCall(viewModel: vm, sharedSettings: sharedSettings)

        XCTAssertEqual(session.phase, .failed)
        XCTAssertFalse(session.isActive)
        XCTAssertTrue(session.keepsCallSurfaceVisible)
        let message = session.errorMessage ?? ""
        XCTAssertTrue(message.contains("ChatGPT"), "Expected honest sign-in guidance, got: \(message)")
        XCTAssertTrue(message.contains("语音与朗读"), "Expected voice settings guidance, got: \(message)")
        // Must NOT retry direct WebRTC for auth failure.
        XCTAssertEqual(peerEngine.connectDirectFlags, [false])
        XCTAssertTrue(peerEngine.closed)
        XCTAssertFalse(VoiceCallRuntimeRegistry.shared.isActive(forConversationId: vm.currentConversationId?.toHexDashString()))
    }

    // MARK: - Standalone Codex Voice Slot, Provider Priority, SIWC Detection & Concise Title

    func testStandaloneCodexVoiceSlotResolvesAccountAndSignalingCredentials() async throws {
        IOSCodexAuthStore.clear(providerId: IOSCodexVoiceAuthSlot.providerId)
        defer { IOSCodexAuthStore.clear(providerId: IOSCodexVoiceAuthSlot.providerId) }

        let sharedSettings = makeIsolatedSettingsStore()
        XCTAssertNil(sharedSettings.signedInCodexVoiceAccount())

        let futureMillis = Int64(Date().timeIntervalSince1970 * 1000) + 3_600_000
        let voiceTokens = IOSCodexAuthTokens(
            accessToken: "voice-slot-access-token",
            refreshToken: "voice-slot-refresh-token",
            expiresAtMillis: futureMillis,
            accountId: "acct_voice_slot",
            email: "voice@example.com",
            planType: "pro",
            idToken: nil
        )
        XCTAssertTrue(IOSCodexAuthStore.save(providerId: IOSCodexVoiceAuthSlot.providerId, tokens: voiceTokens))

        let summary = try XCTUnwrap(sharedSettings.signedInCodexVoiceAccount())
        XCTAssertEqual(summary.providerId, IOSCodexVoiceAuthSlot.providerId)
        XCTAssertEqual(summary.providerName, "ChatGPT 语音通道")
        XCTAssertEqual(summary.email, "voice@example.com")
        XCTAssertEqual(summary.planType, "pro")
        XCTAssertEqual(summary.accountId, "acct_voice_slot")
        XCTAssertEqual(summary.displayLabel, "voice@example.com · pro")

        let credentialProvider = IOSCodexRealtimeCredentialProvider(settingsStore: sharedSettings)
        let resolved = try await credentialProvider.resolveCredentials(forceRefresh: false)
        XCTAssertEqual(resolved.providerId, IOSCodexVoiceAuthSlot.providerId)
        XCTAssertEqual(resolved.accessToken, "voice-slot-access-token")
        XCTAssertEqual(resolved.accountId, "acct_voice_slot")
    }

    func testExistingCodexProviderTakesPrecedenceOverStandaloneVoiceSlotAndEnabledFirst() throws {
        IOSCodexAuthStore.clear(providerId: IOSCodexVoiceAuthSlot.providerId)
        defer { IOSCodexAuthStore.clear(providerId: IOSCodexVoiceAuthSlot.providerId) }

        let sharedSettings = makeIsolatedSettingsStore()
        let futureMillis = Int64(Date().timeIntervalSince1970 * 1000) + 3_600_000

        XCTAssertTrue(IOSCodexAuthStore.save(
            providerId: IOSCodexVoiceAuthSlot.providerId,
            tokens: IOSCodexAuthTokens(
                accessToken: "slot-tok",
                refreshToken: "slot-ref",
                expiresAtMillis: futureMillis,
                accountId: "acct_slot",
                email: "slot@example.com",
                planType: "plus",
                idToken: nil
            )
        ))

        let disabledCodex = sharedSettings.addProvider(
            IosSettingsMutations.shared.buildOpenAIProvider(
                name: "Disabled Codex",
                apiKey: "",
                baseUrl: IOSCodexOAuthConstants.codexBackendBaseUrl,
                modelName: "GPT",
                modelId: "gpt-5.4"
            )
        )
        let disabledId = disabledCodex.id.description()
        defer { IOSCodexAuthStore.clear(providerId: disabledId) }
        _ = sharedSettings.setOpenAIAuthMode(providerId: disabledId, authMode: .codexOauth)
        _ = sharedSettings.updateProviderBasics(providerId: disabledId, name: "Disabled Codex", enabled: false)
        XCTAssertTrue(IOSCodexAuthStore.save(
            providerId: disabledId,
            tokens: IOSCodexAuthTokens(
                accessToken: "disabled-tok",
                refreshToken: "disabled-ref",
                expiresAtMillis: futureMillis,
                accountId: "acct_disabled",
                email: "disabled@example.com",
                planType: "plus",
                idToken: nil
            )
        ))

        // Disabled Codex provider still takes priority over standalone slot when no enabled Codex exists.
        let afterDisabled = try XCTUnwrap(sharedSettings.signedInCodexVoiceAccount())
        XCTAssertEqual(afterDisabled.providerId, disabledId)
        XCTAssertEqual(afterDisabled.providerName, "Disabled Codex")

        let enabledCodex = sharedSettings.addProvider(
            IosSettingsMutations.shared.buildOpenAIProvider(
                name: "Enabled Codex",
                apiKey: "",
                baseUrl: IOSCodexOAuthConstants.codexBackendBaseUrl,
                modelName: "GPT",
                modelId: "gpt-5.4"
            )
        )
        let enabledId = enabledCodex.id.description()
        defer { IOSCodexAuthStore.clear(providerId: enabledId) }
        _ = sharedSettings.setOpenAIAuthMode(providerId: enabledId, authMode: .codexOauth)
        XCTAssertTrue(IOSCodexAuthStore.save(
            providerId: enabledId,
            tokens: IOSCodexAuthTokens(
                accessToken: "enabled-tok",
                refreshToken: "enabled-ref",
                expiresAtMillis: futureMillis,
                accountId: "acct_enabled",
                email: "enabled@example.com",
                planType: "pro",
                idToken: nil
            )
        ))

        // Enabled Codex provider wins over disabled Codex provider and standalone slot.
        let afterEnabled = try XCTUnwrap(sharedSettings.signedInCodexVoiceAccount())
        XCTAssertEqual(afterEnabled.providerId, enabledId)
        XCTAssertEqual(afterEnabled.providerName, "Enabled Codex")
        XCTAssertEqual(afterEnabled.email, "enabled@example.com")
    }

    func testSignedInChatGptSiwcEmailDetectionAndIsolationFromCodexVoiceSlot() throws {
        IOSCodexAuthStore.clear(providerId: IOSCodexVoiceAuthSlot.providerId)
        let sharedSettings = makeIsolatedSettingsStore()
        XCTAssertNil(sharedSettings.signedInChatGptSiwcEmail())

        let siwcProvider = sharedSettings.addProvider(
            IosSettingsMutations.shared.buildOpenAIProvider(
                name: "Official ChatGPT",
                apiKey: "",
                baseUrl: IOSChatGptSiwcConstants.apiBaseUrl,
                modelName: "GPT",
                modelId: "gpt-5.4"
            )
        )
        let siwcId = siwcProvider.id.description()
        defer { IOSChatGptSiwcAuthStore.clearAll(providerId: siwcId) }
        _ = sharedSettings.setOpenAIAuthMode(providerId: siwcId, authMode: .chatgptSiwc)

        // Mode is SIWC but no Keychain credentials yet.
        XCTAssertNil(sharedSettings.signedInChatGptSiwcEmail())

        let futureMillis = Int64(Date().timeIntervalSince1970 * 1000) + 3_600_000
        let credsWithEmail = IOSChatGptSiwcCredentials(
            clientId: "client_123",
            accessToken: "siwc_access",
            refreshToken: "siwc_refresh",
            expiresAtMillis: futureMillis,
            scope: IOSChatGptSiwcConstants.scope,
            idToken: "id_tok",
            subject: "sub_1",
            email: "soul99soul@gmail.com",
            name: "Soul"
        )
        XCTAssertTrue(IOSChatGptSiwcAuthStore.save(providerId: siwcId, credentials: credsWithEmail))
        XCTAssertEqual(sharedSettings.signedInChatGptSiwcEmail(), "soul99soul@gmail.com")
        // SIWC login alone must NOT be misclassified as a signed-in Codex voice account.
        XCTAssertNil(sharedSettings.signedInCodexVoiceAccount())

        // Fallback to name when email is absent.
        let credsNameOnly = IOSChatGptSiwcCredentials(
            clientId: "client_123",
            accessToken: "siwc_access",
            refreshToken: "siwc_refresh",
            expiresAtMillis: futureMillis,
            scope: IOSChatGptSiwcConstants.scope,
            idToken: "id_tok",
            subject: "sub_1",
            email: nil,
            name: "Display Name"
        )
        XCTAssertTrue(IOSChatGptSiwcAuthStore.save(providerId: siwcId, credentials: credsNameOnly))
        XCTAssertEqual(sharedSettings.signedInChatGptSiwcEmail(), "Display Name")

        // Fallback to provider name when both email and name are absent.
        let credsProviderNameFallback = IOSChatGptSiwcCredentials(
            clientId: "client_123",
            accessToken: "siwc_access",
            refreshToken: "siwc_refresh",
            expiresAtMillis: futureMillis,
            scope: IOSChatGptSiwcConstants.scope,
            idToken: "id_tok",
            subject: "sub_1",
            email: "   ",
            name: nil
        )
        XCTAssertTrue(IOSChatGptSiwcAuthStore.save(providerId: siwcId, credentials: credsProviderNameFallback))
        XCTAssertEqual(sharedSettings.signedInChatGptSiwcEmail(), "Official ChatGPT")
    }

    func testCodexRealtimeTitleIsConciseAndErrorGuidesToVoiceSettings() {
        XCTAssertEqual(IOSVoiceCallEngineMode.codexRealtime.title, "ChatGPT 极速语音")
        XCTAssertFalse(IOSVoiceCallEngineMode.codexRealtime.title.contains("WebRTC"))
        XCTAssertTrue(IOSVoiceCallEngineMode.codexRealtime.detail.contains("WebRTC"))
        XCTAssertTrue(IOSVoiceCallEngineMode.codexRealtime.detail.contains("gpt-live-1.1-codex"))

        let errorText = CodexRealtimeError.notSignedIn.errorDescription ?? ""
        XCTAssertTrue(errorText.contains("设置 → 语音与朗读"))
        XCTAssertTrue(errorText.contains("ChatGPT 语音通道"))
        XCTAssertTrue(errorText.contains("全能模式"))
    }

    // MARK: - Helpers

    private func makeIsolatedSettingsStore() -> IOSSharedSettingsStore {
        let suite = "CodexRealtimeVoiceTest-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        var memory: [String: String] = [:]
        return IOSSharedSettingsStore(
            userDefaults: defaults,
            loadCredential: { memory[$0] },
            storeCredential: { k, v in memory[k] = v; return true },
            deleteCredential: { k in memory.removeValue(forKey: k); return true }
        )
    }

    private func waitUntil(
        timeoutSeconds: TimeInterval = 3.0,
        condition: @MainActor () -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while !condition() {
            if Date() > deadline {
                XCTFail("Timed out waiting for realtime condition")
                return
            }
            try await Task.sleep(for: .milliseconds(15))
        }
    }
}

// MARK: - Deterministic Test Doubles

private actor SleepRecorder {
    private var delays: [Int] = []
    func record(_ ms: Int) { delays.append(ms) }
    func recorded() -> [Int] { delays }
}

private struct StubCredentialProvider: CodexRealtimeCredentialProviding {
    let result: Result<CodexRealtimeCredentials, Error>
    func resolveCredentials(forceRefresh: Bool) async throws -> CodexRealtimeCredentials {
        try result.get()
    }
}

private actor StubHTTPTransport: CodexRealtimeHTTPTransport {
    private var queue: [(Data, HTTPURLResponse)]
    init(responses: [(Data, HTTPURLResponse)]) {
        self.queue = responses
    }
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        guard !queue.isEmpty else {
            throw CodexRealtimeError.httpFailure(statusCode: 500, message: "No stub response left")
        }
        return queue.removeFirst()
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
            throw CodexRealtimeWebSocketConnectError.transport("No stub outcome")
        }
        return try outcomes.removeFirst().get()
    }

    func capturedRequests() -> [URLRequest] { requests }
}

private final class FakeWebSocketConnection: CodexRealtimeWebSocketConnection, @unchecked Sendable {
    private let lock = NSLock()
    private var sent: [String] = []
    private var incomingBuffer: [String] = []
    private var waitingReceiver: CheckedContinuation<String, Error>?
    private var isClosed = false

    func pushIncoming(_ text: String) {
        let cont: CheckedContinuation<String, Error>? = lock.withLock {
            if let waiting = waitingReceiver {
                waitingReceiver = nil
                return waiting
            }
            incomingBuffer.append(text)
            return nil
        }
        cont?.resume(returning: text)
    }

    func sentPayloads() -> [String] {
        lock.withLock { sent }
    }

    func sendText(_ text: String) async throws {
        lock.withLock { sent.append(text) }
    }

    func receiveText() async throws -> String {
        try await withCheckedThrowingContinuation { cont in
            let immediate: Result<String, Error>? = lock.withLock {
                if isClosed {
                    return .failure(CancellationError())
                }
                if !incomingBuffer.isEmpty {
                    return .success(incomingBuffer.removeFirst())
                }
                waitingReceiver = cont
                return nil
            }
            if let immediate {
                cont.resume(with: immediate)
            }
        }
    }

    func close(code: URLSessionWebSocketTask.CloseCode) {
        let cont: CheckedContinuation<String, Error>? = lock.withLock {
            isClosed = true
            let current = waitingReceiver
            waitingReceiver = nil
            return current
        }
        cont?.resume(throwing: CancellationError())
    }
}

@MainActor
private final class StubRealtimePeerEngine: CodexRealtimePeerConnectionEngine {
    var onConnectionLost: ((String) -> Void)?
    var onRouteChanged: ((VoiceAudioRoute) -> Void)?

    private let failFirstDirectFalse: Bool
    var connectDirectFlags: [Bool] = []
    var isMuted = false
    var remoteVolume: Double = 1.0
    var closed = false

    init(failFirstDirectFalse: Bool) {
        self.failFirstDirectFalse = failFirstDirectFalse
    }

    func connect(
        direct: Bool,
        exchangeOffer: @escaping (_ offerSDP: String) async throws -> String
    ) async throws {
        closed = false
        connectDirectFlags.append(direct)
        _ = try await exchangeOffer("v=0\r\no=- 1 1 IN IP4 127.0.0.1\r\ns=-\r\nt=0 0\r\n")
        if failFirstDirectFalse && !direct {
            throw CodexRealtimeError.webRTCFailure("simulated VPN UDP drop")
        }
    }

    func setInputMuted(_ muted: Bool) { isMuted = muted }
    func setRemoteVolume(_ value: Double) { remoteVolume = value }
    func toggleSpeakerRoute() {}
    func currentAudioRoute() -> VoiceAudioRoute { .speaker }
    func pollAudioLevels() async -> CodexRealtimeAudioLevels {
        CodexRealtimeAudioLevels(inputLevel: 0.1, outputLevel: 0.2)
    }
    func close() { closed = true }
}

@MainActor
private final class StubDelegationExecutor: CodexRealtimeDelegationExecuting {
    let resultText: String
    var receivedPrompts: [String] = []
    var cancelCount = 0

    init(resultText: String) {
        self.resultText = resultText
    }

    func executeDelegation(
        prompt: String,
        onStatus: @escaping @MainActor (String?) -> Void
    ) async throws -> String {
        receivedPrompts.append(prompt)
        onStatus("正在查询天气与日程…")
        return resultText
    }

    func cancelActiveDelegation() {
        cancelCount += 1
    }
}

@MainActor
private final class StubRealtimePermissionChecker: VoiceCallPermissionChecking {
    let granted: Bool
    var lastRequireSpeechRecognition: Bool?

    init(granted: Bool) {
        self.granted = granted
    }

    func ensurePermissions(requireSpeechRecognition: Bool) async -> (granted: Bool, message: String?, needsSettings: Bool) {
        lastRequireSpeechRecognition = requireSpeechRecognition
        return (granted, granted ? nil : "无权限", false)
    }

    func openAppSettings() {}
}

@MainActor
private final class UnusedAudioPipelineSpy: VoiceAudioPipelineControlling {
    var currentRoute: VoiceAudioRoute = .speaker
    var supportsAutomaticBargeIn = true
    var isMuted = false
    var onAudioBuffer: ((AVAudioPCMBuffer) -> Void)?
    var onInputLevelChanged: ((Float) -> Void)?
    var onSpeechActivityChanged: ((Bool) -> Void)?
    var onBargeInDetected: (() -> Void)?
    var onRouteChanged: ((VoiceAudioRoute) -> Void)?
    var onSessionInterrupted: ((Bool) -> Void)?
    var started = false

    func start() async throws { started = true }
    func stop() { started = false }
    func setMuted(_ muted: Bool) { isMuted = muted }
    func setAgentSpeaking(_ speaking: Bool, allowAutoBargeIn: Bool) {}
    func toggleSpeakerOverride() {}
    func playReadyCue() {}
    func playSubtleThinkingCue() {}
}
