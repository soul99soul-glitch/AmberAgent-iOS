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

    // MARK: - Step 1: POST realtime/calls Request Construction & Voice Selection

    func testCreateCallNegotiatesAndCachesOnlyOnModelRejection() async throws {
        let credentials = CodexRealtimeCredentials(accessToken: "stub", accountId: "test", providerId: "test")
        let provider = StubCredentialProvider(result: .success(credentials))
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
        for (code, message) in [(400, "invalid_request: bad SDP"), (404, "invalid_request: bad SDP"),
                                (400, "voice session expired"), (422, "unsupported video SDP"),
                                (403, "unsupported model"), (429, "unsupported voice"), (500, "unsupported model")] {
            let failure = response(code, message)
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
        XCTAssertEqual(session["model"] as? String, "gpt-live-1.2-codex")
        XCTAssertEqual(session["instructions"] as? String, "你是 Amber，用自然口语聊天。")
        let audio = try XCTUnwrap(session["audio"] as? [String: [String: String]])
        XCTAssertEqual(audio, ["output": ["voice": "juniper"]])
        XCTAssertNil(session["voice"])
        let delegation = try XCTUnwrap(session["delegation"] as? [String: Any])
        XCTAssertEqual(delegation["type"] as? String, "client")
        XCTAssertEqual(delegation["ack_filler"] as? Bool, true)
        let items = try XCTUnwrap(session["initial_items"] as? [[String: Any]])
        XCTAssertEqual(items.count, 2)
        XCTAssertEqual(items[0]["role"] as? String, "user")
        XCTAssertEqual(items[1]["role"] as? String, "assistant")
    }

    func testVoiceCatalogAndSettingsBackwardCompatibility() throws {
        let mandarin = ["wutong", "yulan"]
        let american = ["breeze", "ember", "juniper", "cove", "sol", "spruce", "bubbie", "maple"]
        let legacy = american + ["arbor", "vale"]
        let additional = ["bailin", "tanyang", "halo", "vesper", "pearl", "quartz", "ripple", "willow", "stone", "aabha"]
        let expectedVoices = mandarin + legacy + additional
        XCTAssertEqual(CodexRealtimeVoice.Group.allCases.flatMap(\.voices), CodexRealtimeVoice.allCases)
        XCTAssertEqual(CodexRealtimeVoice.Group.mandarin.voices.map(\.shortLabel), ["梧桐", "玉兰"])
        XCTAssertEqual(CodexRealtimeVoice.Group.american.voices.map(\.rawValue), american)
        let credentials = CodexRealtimeCredentials(accessToken: "stub", accountId: "test", providerId: "test")
        for voice in CodexRealtimeVoice.allCases {
            let json = Data(#"{"codexRealtimeVoice":"\#(voice.rawValue)"}"#.utf8)
            let settings = try JSONDecoder().decode(IOSVoiceSettings.self, from: json)
            XCTAssertEqual(settings.codexRealtimeVoice, voice)
            XCTAssertEqual(try JSONEncoder().encode(voice), Data("\"\(voice.rawValue)\"".utf8))
            for model in CodexRealtimeConstants.modelFallbackChain {
                let request = try CodexRealtimeWireProtocol.makeCreateCallRequest(
                    offerSDP: "v=0", voice: voice, instructions: "test", credentials: credentials, sessionId: "id", model: model
                )
                let expected = model == "gpt-live-1.1-codex" && !legacy.contains(voice.rawValue) ? "cove" : voice.rawValue
                XCTAssertEqual(try requestedVoice(request), expected)
            }
        }
        let unknown = Data(#"{"codexRealtimeVoice":"future","systemSpeechSpeed":1.5}"#.utf8)
        let preserved = try JSONDecoder().decode(IOSVoiceSettings.self, from: unknown)
        XCTAssertEqual(preserved.codexRealtimeVoice, .cove)
        XCTAssertEqual(preserved.systemSpeechSpeed, 1.5)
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

    private func requestedVoice(_ request: URLRequest) throws -> String? {
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
        let session = try XCTUnwrap(body["session"] as? [String: Any])
        guard let audio = session["audio"] else { return nil }
        let output = try XCTUnwrap(audio as? [String: [String: String]])
        return try XCTUnwrap(output["output"]?["voice"])
    }

    func testVoiceNegotiationPreservesSelectionAndFallsBackOnlyOnExplicitRejection() async throws {
        let credentials = CodexRealtimeCredentials(accessToken: "stub", accountId: "test", providerId: "test")
        let provider = StubCredentialProvider(result: .success(credentials))
        func response(_ code: Int, _ body: String) -> (Data, HTTPURLResponse) {
            (Data(body.utf8), HTTPURLResponse(url: CodexRealtimeWireProtocol.makeCreateCallURL(), statusCode: code,
                httpVersion: nil, headerFields: ["Location": "/realtime/calls/rtc_voice"])!)
        }
        let ok = response(201, "v=0\r\no=- 1 2 IN IP4 127.0.0.1\r\ns=-\r\nt=0 0\r\n")
        let cache = CodexRealtimeSignalingClient.ModelCache()
        await cache.remember(2, for: CodexRealtimeConstants.defaultCodexBaseURL, account: "test")
        let rejected = response(400, #"{"error":{"param":"session.audio.output.voice"}}"#)
        let transport = StubHTTPTransport(responses: [rejected, ok, ok])
        let client = CodexRealtimeSignalingClient(credentialProvider: provider, httpTransport: transport, modelCache: cache)
        for _ in 0..<2 {
            let result = try await client.createCall(offerSDP: "v=0", voice: .wutong, instructions: "test")
            XCTAssertEqual(result.model, "gpt-live-1.2")
        }
        let requests = await transport.requests
        XCTAssertEqual(try requests.map(requestedVoice), ["wutong", "wutong", "wutong"])

        for fieldRejected in [true, false] {
            let failure = response(422, fieldRejected ? "Unknown parameter: session.audio" : "Invalid voice: yulan")
            let http = StubHTTPTransport(responses: [failure, failure, ok])
            let attempt = CodexRealtimeSignalingClient(credentialProvider: provider, httpTransport: http, modelCache: .init())
            let result = try await attempt.createCall(offerSDP: "v=0", voice: .yulan, instructions: "test")
            XCTAssertEqual(result.model, "gpt-live-1.2")
            let sent = await http.requests
            XCTAssertEqual(try sent.map(requestedVoice), ["yulan", "yulan", fieldRejected ? nil : "cove"])
        }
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
            XCTAssertEqual(obj["type"] as? String, "delegation.context.append")
            XCTAssertEqual(obj["delegation_item_id"] as? String, "del_42")
            XCTAssertNil(obj["text"])
            let content = try XCTUnwrap(obj["content"] as? [[String: Any]])
            XCTAssertEqual(content.count, 1)
            XCTAssertEqual(content.first?["type"] as? String, "input_text")
            let chunkText = try XCTUnwrap(content.first?["text"] as? String)
            XCTAssertLessThanOrEqual(chunkText.utf8.count, 500)
            reassembled.append(chunkText)
        }
        XCTAssertEqual(reassembled, sample)

        let sessionPayloads = CodexRealtimeWireProtocol.makeSessionContextAppendPayloads(
            text: "补充一条上下文",
            channel: .speakable
        )
        XCTAssertEqual(sessionPayloads.count, 1)
        let sessionObj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(sessionPayloads[0].utf8)) as? [String: Any])
        XCTAssertEqual(sessionObj["type"] as? String, "session.context.append")
        XCTAssertEqual(sessionObj["channel"] as? String, "speakable")
        XCTAssertNil(sessionObj["text"])
        let sessionContent = try XCTUnwrap(sessionObj["content"] as? [[String: Any]])
        XCTAssertEqual(sessionContent.first?["type"] as? String, "input_text")
        XCTAssertEqual(sessionContent.first?["text"] as? String, "补充一条上下文")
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
            XCTAssertEqual(json["type"] as? String, "delegation.context.append")
            XCTAssertEqual(json["delegation_item_id"] as? String, "del_weather_1")
            XCTAssertNil(json["text"])
            let content = try XCTUnwrap(json["content"] as? [[String: Any]])
            XCTAssertEqual(content.first?["type"] as? String, "input_text")
            let text = try XCTUnwrap(content.first?["text"] as? String)
            XCTAssertLessThanOrEqual(text.utf8.count, 500)
            reassembledResult.append(text)
        }
        let tag = try XCTUnwrap(reassembledResult.range(
            of: #"^\[当前 \d{2}:\d{2} · 已通话 \d+ 分钟 · 距上次互动 \d+ (秒|分钟)\] "#,
            options: .regularExpression
        ))
        XCTAssertEqual(String(reassembledResult[tag.upperBound...]), longBrainResult)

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
        XCTAssertTrue(IOSVoiceCallEngineMode.codexRealtime.detail.contains("gpt-live-1.2-codex"))

        let errorText = CodexRealtimeError.notSignedIn.errorDescription ?? ""
        XCTAssertTrue(errorText.contains("设置 → 语音与朗读"))
        XCTAssertTrue(errorText.contains("ChatGPT 语音通道"))
        XCTAssertTrue(errorText.contains("全能模式"))
    }

    func testRealtimeErrorLocalizationAutoClearAndDelegationTimelineDeduplication() async throws {
        // 1. Prompt hardening & error localizer
        let instructions = CodexRealtimePromptBuilder.buildInstructions(agentName: "Amber")
        XCTAssertTrue(instructions.contains("不要假装正在看屏幕"))
        XCTAssertTrue(instructions.contains("第一时间如实口头告知用户"))
        XCTAssertEqual(
            CodexRealtimeErrorLocalizer.localizeServerError(code: "invalid_request_error", rawMessage: "Invalid value: 'delegation.context_append'"),
            "实时语音服务未接受这次请求，请重试。"
        )
        XCTAssertEqual(
            CodexRealtimeErrorLocalizer.localizeServerError(code: "rate_limit_exceeded", rawMessage: "Too many requests"),
            "实时语音请求过于频繁，请稍后再试。"
        )

        // 2. Hidden delegation trigger filtering (timeline + initial_items)
        let hiddenTrigger = UIMessage(
            id: KotlinUuid.companion.random(),
            role: .user,
            parts: [IosToolOutputJsonBridge.shared.textPart(
                text: "改写后的内部委派指令",
                metadata: ChatVoiceDelegationMetadata.makeMetadata(delegationItemId: "del_hidden")
            )],
            annotations: [],
            createdAt: chatNowLocalDateTime(),
            finishedAt: nil,
            modelId: nil,
            usage: nil,
            translation: nil
        )
        XCTAssertTrue(ChatMessageProjector.isVoiceDelegationTrigger(hiddenTrigger))
        XCTAssertFalse(ChatMessageProjector.isVisibleInTimeline(hiddenTrigger))
        XCTAssertFalse(NativeTimelineMessageFacts(message: hiddenTrigger).isVisibleInTimeline)
        XCTAssertTrue(CodexRealtimePromptBuilder.buildInitialItems(from: [hiddenTrigger]).isEmpty)

        // 3. Full realtime call: non-silent localized error notice + auto-clear + delegation ack-filler & summary deduplication
        let sharedSettings = makeIsolatedSettingsStore()
        let vm = ChatViewModel(settingsStore: SettingsStore(userDefaults: sharedSettings.defaults), sharedSettings: sharedSettings)
        let creds = CodexRealtimeCredentials(accessToken: "tok", accountId: "acct", providerId: "codex-1")
        let answerSDP = "v=0\r\no=- 1 1 IN IP4 127.0.0.1\r\ns=-\r\nt=0 0\r\n"
        let okResponse = HTTPURLResponse(
            url: CodexRealtimeWireProtocol.makeCreateCallURL(),
            statusCode: 201,
            httpVersion: "HTTP/1.1",
            headerFields: ["Location": "https://chatgpt.com/backend-api/codex/realtime/calls/rtc_dedup_01"]
        )!
        let fakeSocket = FakeWebSocketConnection()
        let signalingClient = CodexRealtimeSignalingClient(
            credentialProvider: StubCredentialProvider(result: .success(creds)),
            httpTransport: StubHTTPTransport(responses: [(Data(answerSDP.utf8), okResponse)]),
            webSocketConnector: ScriptedWebSocketConnector(outcomes: [.success(fakeSocket)])
        )
        let peerEngine = StubRealtimePeerEngine(failFirstDirectFalse: false)
        let controlledExecutor = ControlledDelegationExecutor()
        let transport = CodexRealtimeVoiceTransport(
            signalingClient: signalingClient,
            peerEngine: peerEngine,
            delegationExecutor: controlledExecutor,
            voice: .cove,
            instructions: instructions
        )
        let session = VoiceCallSession(
            permissionChecker: StubRealtimePermissionChecker(granted: true),
            audioPipeline: UnusedAudioPipelineSpy(),
            ttsPlayer: IOSTTSPlayer(),
            transportFactory: { transport },
            fallbackNoticeAutoClearSeconds: 0.15
        )

        await session.startCall(viewModel: vm, sharedSettings: sharedSettings)
        XCTAssertEqual(session.phase, .listening)

        // Server English error -> localized Chinese fallbackNotice (non-silent) -> auto-clears
        fakeSocket.pushIncoming(#"{"type":"error","error":{"code":"invalid_request_error","message":"Invalid value: 'delegation.context_append'. Supported values are: 'delegation.context.append'."}}"#)
        try await waitUntil { session.fallbackNotice == "实时语音服务未接受这次请求，请重试。" }
        XCTAssertNil(session.errorMessage)
        try await waitUntil { session.fallbackNotice == nil }

        // Immediate clear on new user speech
        fakeSocket.pushIncoming(#"{"type":"error","error":{"code":"timeout","message":"Request timed out"}}"#)
        try await waitUntil { session.fallbackNotice == "实时语音响应超时，请稍后再试。" }
        fakeSocket.pushIncoming(#"{"type":"input_transcript.added","item":{"id":"u1","text":"帮我查日程"}}"#)
        try await waitUntil { session.fallbackNotice == nil && session.phase == .hearing }

        // Delegation starts before user turn.done -> flushes user bubble synchronously & enters .acting
        fakeSocket.pushIncoming(#"{"type":"delegation.created","item":{"id":"del_1","type":"delegation","target":"client","content":[{"type":"input_text","text":"查询用户今天的日程"}]}}"#)
        try await waitUntil { controlledExecutor.isWaiting && session.phase == .acting }

        // The spoken acknowledgement appears in live captions and the transcript while the main brain works.
        fakeSocket.pushIncoming(#"{"type":"output_transcript.added","item":{"id":"ack1","text":"好的，我马上查一下"}}"#)
        try await waitUntil { session.liveAgentCaption.contains("马上查一下") }
        XCTAssertEqual(session.phase, .acting)
        // Main brain finishes with a visible authoritative reply -> phase recovers to .listening
        vm.appendRealtimeVoiceTranscriptMessage(role: .assistant, text: "【主脑权威回复】下午三点有产品评审会。")
        controlledExecutor.complete(with: CodexRealtimeDelegationOutcome(text: "下午三点有产品评审会。", producedVisibleTimelineReply: true))
        try await waitUntil { session.phase == .listening && !fakeSocket.sentPayloads().isEmpty }

        fakeSocket.pushIncoming(#"{"type":"turn.done","turn":{"id":"ack1","role":"assistant","transcript":"好的，我马上查一下"}}"#)
        try await waitUntil { vm.messages.contains { ChatMessageProjector.isVoiceCallTranscript($0) && $0.toText() == "好的，我马上查一下" } }

        // Final user transcript updates the flushed transcript in-place (no duplicate user message, stays folded out of timeline)
        fakeSocket.pushIncoming(#"{"type":"turn.done","turn":{"id":"u1","role":"user","transcript":"帮我查今天的日程"}}"#)
        try await waitUntil { vm.messages.contains { $0.toText() == "帮我查今天的日程" } }
        XCTAssertEqual(vm.messages.filter { $0.role == .user && ChatMessageProjector.isVoiceCallTranscript($0) }.count, 1)
        XCTAssertEqual(vm.messages.filter { $0.role == .user && ChatMessageProjector.isVisibleInTimeline($0) }.count, 0)

        // Codex speaks concise summary -> NOT duplicated onto timeline because main brain already replied
        fakeSocket.pushIncoming(#"{"type":"output_transcript.added","item":{"id":"sum1","text":"你下午三点有个评审会。"}}"#)
        fakeSocket.pushIncoming(#"{"type":"turn.done","turn":{"id":"sum1","role":"assistant","transcript":"你下午三点有个评审会。"}}"#)
        try await waitUntil { vm.messages.contains { ChatMessageProjector.isVoiceCallTranscript($0) && $0.toText() == "你下午三点有个评审会。" } }

        // Ordinary chitchat turn (no delegation) -> persists normally
        fakeSocket.pushIncoming(#"{"type":"turn.done","turn":{"id":"u2","role":"user","transcript":"谢谢你"}}"#)
        fakeSocket.pushIncoming(#"{"type":"turn.done","turn":{"id":"a2","role":"assistant","transcript":"不客气，随时叫我。"}}"#)
        try await waitUntil {
            vm.messages.contains { $0.role == .assistant && $0.toText() == "不客气，随时叫我。" }
        }

        session.endCall()
        let card = try XCTUnwrap(vm.messages.last.flatMap(ChatVoiceCallMetadata.summaryCard))
        XCTAssertEqual(ChatVoiceCallMetadata.transcriptEntries(forCallId: card.callId, in: vm.messages).map(\.text), [
            "帮我查今天的日程", "好的，我马上查一下", "你下午三点有个评审会。", "谢谢你", "不客气，随时叫我。"
        ])
        XCTAssertEqual(vm.messages.filter(ChatMessageProjector.isVisibleInTimeline).map { $0.toText() }.first, "【主脑权威回复】下午三点有产品评审会。")
    }

    func testCodexManualInterruptMutesUntilAssistantTurnDoneWithoutCancellingWork() async throws {
        let settings = makeIsolatedSettingsStore()
        let vm = ChatViewModel(settingsStore: SettingsStore(userDefaults: settings.defaults), sharedSettings: settings)
        let socket = FakeWebSocketConnection()
        let peer = StubRealtimePeerEngine(failFirstDirectFalse: false)
        let executor = ControlledDelegationExecutor()
        let response = HTTPURLResponse(
            url: CodexRealtimeWireProtocol.makeCreateCallURL(), statusCode: 201, httpVersion: nil,
            headerFields: ["Location": "https://chatgpt.com/backend-api/codex/realtime/calls/rtc_interrupt_1"]
        )!
        let signaling = CodexRealtimeSignalingClient(
            credentialProvider: StubCredentialProvider(result: .success(
                CodexRealtimeCredentials(accessToken: "test", accountId: "acct", providerId: "codex-1")
            )),
            httpTransport: StubHTTPTransport(responses: [(Data("v=0\r\no=- 1 1 IN IP4 127.0.0.1\r\ns=-\r\nt=0 0\r\n".utf8), response)]),
            webSocketConnector: ScriptedWebSocketConnector(outcomes: [.success(socket)])
        )
        let transport = CodexRealtimeVoiceTransport(
            signalingClient: signaling, peerEngine: peer, delegationExecutor: executor, instructions: "Amber"
        )
        let session = VoiceCallSession(
            permissionChecker: StubRealtimePermissionChecker(granted: true),
            transportFactory: { transport }, postCallDigestEnabled: false
        )
        await session.startCall(viewModel: vm, sharedSettings: settings)
        defer { session.endCall() }
        for delegated in [false, true] {
            let id = delegated ? "second" : "first"
            if delegated {
                socket.pushIncoming(#"{"type":"delegation.created","item":{"id":"d1","type":"delegation","target":"client","content":[{"type":"input_text","text":"查日程"}]}}"#)
                try await waitUntil { executor.isWaiting }
            }
            session.setRemoteVolume(0.7)
            socket.pushIncoming(#"{"type":"output_transcript.added","item":{"id":"\#(id)","text":"开始"}}"#)
            try await waitUntil { session.liveAgentCaption == "开始" }
            session.interruptAndListen()
            XCTAssertEqual(peer.remoteVolume, 0)
            session.setRemoteVolume(0.4)
            socket.pushIncoming(#"{"type":"output_transcript.added","item":{"id":"\#(id)","text":"后半段"}}"#)
            socket.pushIncoming(#"{"type":"input_transcript.added","item":{"id":"user","text":"继续"}}"#)
            try await waitUntil { session.liveUserTranscript == "继续" }
            XCTAssertEqual(peer.remoteVolume, 0)
            XCTAssertEqual(session.liveAgentCaption, "")
            socket.pushIncoming(#"{"type":"turn.done","turn":{"id":"\#(id)","role":"assistant","transcript":"开始后半段"}}"#)
            try await waitUntil { peer.remoteVolume == 0.4 }
            XCTAssertEqual(executor.isWaiting, delegated)
        }
        XCTAssertFalse(vm.messages.contains { $0.toText().contains("后半段") })
        executor.complete(with: .init(text: "已查到"))
        try await waitUntil { !transport.hasActiveDelegation }
        socket.pushIncoming(#"{"type":"output_transcript.added","item":{"id":"final","text":"下一轮"}}"#)
        try await waitUntil { session.liveAgentCaption == "下一轮" && session.phase == .speaking }
    }

    func testLocalDelegationKeepsItsRunOnBackgroundAndIgnoresAnotherReply() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = IOSConversationStore(baseDirectory: directory)
        await store.bootstrap()
        let settings = makeIsolatedSettingsStore()
        let provider = settings.addProvider(IosSettingsMutations.shared.buildOpenAIProvider(
            name: "Test", apiKey: "test", baseUrl: "https://example.test/v1", modelName: "Test", modelId: "test"
        ))
        settings.setCurrentChatModelId(try XCTUnwrap(provider.models.first).id.description())
        let scripted = IOSChatScriptedStreamingProvider(streams: [])
        let db = IosDatabaseFactory.shared.createDatabase(atFilePath: directory.appendingPathComponent("runs.db").path)
        let vm = ChatViewModel(settingsStore: SettingsStore(userDefaults: settings.defaults), sharedSettings: settings,
                               searchTransport: IOSForegroundNoopSearchTransport(), autoGenerateResponses: true,
                               auxiliaryTextProvider: scripted, agentRuntimeDao: db.agentRuntimeDao())
        vm.conversationStore = store
        vm.kernelTextProviderOverrideForTesting = scripted
        vm.reloadFromStore()
        let owner = IOSPhoneControlController.shared.ownerRunID
        var boundItem: String?
        let transport = CascadedVoiceCallTransport(viewModel: vm, executionTarget: .local, isCloudMainDialogueActive: false,
            bindPhoneSlot: { slot, item in
                boundItem = item
                XCTAssertNil(slot.voiceCallId)
            })
        defer { transport.stop() }
        var text = ""
        var completed = false
        transport.attach(callbacks: .init(onAssistantTextDelta: { text += $0 }, onAssistantTurnCompleted: { completed = true },
                                          onAssistantTurnFailed: { XCTFail($0) }, onStatusChanged: { _, _ in }))
        try await transport.submitDelegationUtterance("当前任务", delegationItemId: "d1")
        XCTAssertEqual(boundItem, "d1")
        XCTAssertEqual(IOSPhoneControlController.shared.ownerRunID, owner)
        XCTAssertFalse(vm.handoffGenerationToBackgroundIfNeeded(honorKeepAliveLease: true))
        vm.appendRealtimeVoiceTranscriptMessage(role: .assistant, text: "另一条语音回复")
        vm.bumpMessageRevision(reason: .generationCompleted)
        XCTAssertFalse(completed)
        try await waitUntil(timeoutSeconds: 10) { completed }
        XCTAssertEqual(text, "stop")
        XCTAssertEqual(transport.finalLocalReply, "stop")
    }

    func testWebRTCPeerEngineRecoversFromTransientAudioInterruptionAndFailsWhenUnrecoverable() async throws {
        var activationAttempts = 0
        var shouldFailActivations = false
        var failFirstAttemptOnly = true

        let engine = WebRTCPeerConnectionEngine(
            verifyAudioRecovery: {
                activationAttempts += 1
                if shouldFailActivations || (failFirstAttemptOnly && activationAttempts == 1) {
                    throw CocoaError(.fileNoSuchFile)
                }
            },
            interruptionRetryDelayNanoseconds: 10_000_000
        )

        var interruptionStates: [Bool] = []
        var lostReasons: [String] = []
        engine.onAudioInterruptionChanged = { interrupted in
            interruptionStates.append(interrupted)
        }
        engine.onConnectionLost = { reason in
            lostReasons.append(reason)
        }

        // 1. Transient interruption began -> surfaces interrupted state without disconnecting.
        engine.handleAudioSessionInterruption(type: .began, forceActiveForTesting: true)
        XCTAssertEqual(interruptionStates, [true])
        XCTAssertTrue(lostReasons.isEmpty)

        // 2. Interruption ended -> first attempt throws, automatic retry succeeds -> recovered without losing call.
        engine.handleAudioSessionInterruption(type: .ended, forceActiveForTesting: true)
        try await waitUntil { interruptionStates == [true, false] }
        XCTAssertEqual(activationAttempts, 2)
        XCTAssertTrue(lostReasons.isEmpty)

        // 3. Unrecoverable interruption -> both attempts fail -> reports connection lost cleanly.
        failFirstAttemptOnly = false
        shouldFailActivations = true
        engine.handleAudioSessionInterruption(type: .began, forceActiveForTesting: true)
        engine.handleAudioSessionInterruption(type: .ended, forceActiveForTesting: true)
        try await waitUntil { !lostReasons.isEmpty }
        XCTAssertEqual(lostReasons, ["系统音频中断后未能恢复，请重试。"])
    }

    // MARK: - Task 1: Full Persona Placement, Specialist Bot, Legacy Fallback & Local Core Memory

    func testRealtimePromptPlacesFullPersonaFirstAndSupportsSpecialistBotAndLegacyFallback() throws {
        let sharedSettings = makeIsolatedSettingsStore()
        let soulDefaults = UserDefaults(suiteName: "VoiceSoulTest-\(UUID().uuidString)")!
        let soulStore = AgentSoulStore(userDefaults: soulDefaults, settingsStore: sharedSettings)

        let longSoulBody = String(repeating: "你说话豪爽仗义、接地气又靠谱，遇到正事直接拍板给实在主意。", count: 40) // > 1000 chars
        XCTAssertGreaterThan(longSoulBody.count, 1_000)
        soulStore.update(
            displayName: "赵匡胤",
            tagline: "豪爽靠谱的宋朝大哥",
            soulPrompt: longSoulBody,
            userAddressing: "老弟",
            source: .manual
        )

        let botDir = FileManager.default.temporaryDirectory.appendingPathComponent("VoiceBotTest-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: botDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: botDir) }
        let botStore = SpecialistBotStore(
            storageURL: botDir.appendingPathComponent("bots.json"),
            userDefaults: soulDefaults
        )
        let bot = try botStore.create(
            name: "财务军师",
            instructions: "专注帮用户理清家庭预算和现金流，口吻干练直接。",
            tagline: "冷静靠谱的财务参谋"
        )

        // 1. Main conversation resolves full AgentSoulStore fields and puts persona BEFORE spoken/delegation rules.
        let mainPersona = CodexRealtimePromptBuilder.resolvePersonaContext(
            conversationId: UUID().uuidString.lowercased(),
            fallbackAgentName: "Amber",
            sharedSettings: sharedSettings,
            soulStore: soulStore,
            specialistBotStore: botStore
        )
        XCTAssertFalse(mainPersona.isSpecialistBot)
        XCTAssertEqual(mainPersona.displayName, "赵匡胤")
        XCTAssertEqual(mainPersona.userAddressing, "老弟")
        XCTAssertEqual(mainPersona.tagline, "豪爽靠谱的宋朝大哥")
        XCTAssertEqual(mainPersona.soulPrompt, longSoulBody)

        let mainInstructions = CodexRealtimePromptBuilder.buildInstructions(persona: mainPersona)
        let personaRange = try XCTUnwrap(mainInstructions.range(of: "【核心身份与人设"))
        let spokenRange = try XCTUnwrap(mainInstructions.range(of: "【语音通话模式"))
        let delegationRange = try XCTUnwrap(mainInstructions.range(of: "【主脑委派规则】"))
        XCTAssertLessThan(personaRange.lowerBound, spokenRange.lowerBound, "Persona block must be placed at the very top")
        XCTAssertLessThan(spokenRange.lowerBound, delegationRange.lowerBound)
        XCTAssertTrue(mainInstructions.contains("赵匡胤"))
        XCTAssertTrue(mainInstructions.contains("老弟"))
        XCTAssertTrue(mainInstructions.contains("豪爽靠谱的宋朝大哥"))
        XCTAssertTrue(mainInstructions.contains(longSoulBody), "Long soulPrompt must not be truncated at 600 chars")
        XCTAssertTrue(mainInstructions.contains("从接通后的第一句话起"))
        XCTAssertTrue(mainInstructions.contains("默认助手腔"))

        // 2. Specialist Bot conversation uses bot persona instead of main AgentSoul.
        let botPersona = CodexRealtimePromptBuilder.resolvePersonaContext(
            conversationId: bot.conversationId,
            fallbackAgentName: "Amber",
            sharedSettings: sharedSettings,
            soulStore: soulStore,
            specialistBotStore: botStore
        )
        XCTAssertTrue(botPersona.isSpecialistBot)
        XCTAssertEqual(botPersona.displayName, "财务军师")
        XCTAssertEqual(botPersona.tagline, "冷静靠谱的财务参谋")
        XCTAssertTrue(botPersona.soulPrompt.contains("家庭预算"))
        let childPersona = CodexRealtimePromptBuilder.resolvePersonaContext(
            conversationId: nil,
            sharedSettings: sharedSettings,
            soulStore: soulStore,
            specialistBotStore: botStore,
            childDisplayName: "Worker"
        )
        XCTAssertEqual(childPersona, CodexRealtimePersonaContext(displayName: "Worker"))
        let botInstructions = CodexRealtimePromptBuilder.buildInstructions(persona: botPersona)
        XCTAssertTrue(botInstructions.contains("财务军师"))
        XCTAssertTrue(botInstructions.contains("家庭预算"))
        XCTAssertFalse(botInstructions.contains("赵匡胤"))

        // 3. Empty AgentSoulStore.soulPrompt falls back to custom legacy agentSoulMarkdown.
        let legacyDefaults = UserDefaults(suiteName: "VoiceLegacySoul-\(UUID().uuidString)")!
        let legacySettings = makeIsolatedSettingsStore()
        legacySettings.setAgentSoulMarkdown(SettingsKt.DEFAULT_AGENT_SOUL_MARKDOWN)
        let factorySoulStore = AgentSoulStore(userDefaults: legacyDefaults, settingsStore: legacySettings)
        XCTAssertTrue(factorySoulStore.soulPrompt.isEmpty)
        XCTAssertTrue(CodexRealtimePromptBuilder.resolvePersonaContext(
            conversationId: nil, sharedSettings: legacySettings,
            soulStore: factorySoulStore, specialistBotStore: botStore
        ).soulPrompt.isEmpty)
        legacySettings.setAgentSoulMarkdown("你是沉稳温和的旧版人设，习惯称呼用户为先生。")
        let emptySoulStore = AgentSoulStore(userDefaults: legacyDefaults)
        let fallbackPersona = CodexRealtimePromptBuilder.resolvePersonaContext(
            conversationId: UUID().uuidString.lowercased(),
            fallbackAgentName: "Amber",
            sharedSettings: legacySettings,
            soulStore: emptySoulStore,
            specialistBotStore: botStore
        )
        XCTAssertEqual(fallbackPersona.soulPrompt, "你是沉稳温和的旧版人设，习惯称呼用户为先生。")

        // 4. Phase 0 read-only frozen factory snapshot resolution:
        // historical factory defaults (including CRLF/padding) resolve to empty without mutating settings/store,
        // while a 1-character edit is preserved as custom persona.
        let frozenSnapshots = [
            SettingsKt.DEFAULT_AGENT_SOUL_MARKDOWN,
            SettingsKt.DEFAULT_AGENT_SOUL_MARKDOWN_20260901,
            SettingsKt.PREVIOUS_DEFAULT_AGENT_SOUL_MARKDOWN,
            SettingsKt.LEGACY_DEFAULT_AGENT_SOUL_MARKDOWN
        ]
        for snapshot in frozenSnapshots {
            let paddedCrlf = " \r\n" + snapshot.replacingOccurrences(of: "\n", with: "\r\n") + "\r\n "
            let snapDefaults = UserDefaults(suiteName: "VoiceFrozenSnap-\(UUID().uuidString)")!
            let snapSettings = makeIsolatedSettingsStore()
            snapSettings.setAgentSoulMarkdown(paddedCrlf)
            let snapStore = AgentSoulStore(userDefaults: snapDefaults, settingsStore: snapSettings)
            let syncedBefore = snapStore.syncedRevision
            let updatedAtBefore = snapStore.updatedAtMs
            let pendingPushBefore = snapStore.pendingPush
            let resolved = CodexRealtimePromptBuilder.resolvePersonaContext(
                conversationId: nil,
                sharedSettings: snapSettings,
                soulStore: snapStore,
                specialistBotStore: botStore
            )
            XCTAssertTrue(resolved.soulPrompt.isEmpty, "Frozen factory snapshot must not leak into realtime voice instructions")
            XCTAssertEqual(snapStore.syncedRevision, syncedBefore)
            XCTAssertEqual(snapStore.updatedAtMs, updatedAtBefore)
            XCTAssertEqual(snapStore.pendingPush, pendingPushBefore)
            XCTAssertEqual(snapSettings.agentRuntime.agentSoulMarkdown, paddedCrlf)
        }

        let editedDefaults = UserDefaults(suiteName: "VoiceEditedSnap-\(UUID().uuidString)")!
        let editedSettings = makeIsolatedSettingsStore()
        let editedOneChar = SettingsKt.DEFAULT_AGENT_SOUL_MARKDOWN.trimmingCharacters(in: .whitespacesAndNewlines) + "。"
        editedSettings.setAgentSoulMarkdown(editedOneChar)
        let editedStore = AgentSoulStore(userDefaults: editedDefaults, settingsStore: editedSettings)
        let editedResolved = CodexRealtimePromptBuilder.resolvePersonaContext(
            conversationId: nil,
            sharedSettings: editedSettings,
            soulStore: editedStore,
            specialistBotStore: botStore
        )
        XCTAssertEqual(editedResolved.soulPrompt, editedOneChar)
    }

    func testRealtimeLocalMemoryInjectionIncludesProfileAndCoreRecordsAndRespectsGlobalBoundary() throws {
        let now: Int64 = 1_760_000_000_000
        let records = [
            makeMemoryRecord(id: 1, content: "用户习惯中文交流，喜欢干脆利落。", scope: .longTerm, kind: .user, updatedAt: 100),
            makeMemoryRecord(id: 2, content: "用户在做 AmberAgent 跨端个人助理项目。", scope: .core, kind: .project, pinned: true, updatedAt: 200),
            makeMemoryRecord(id: 3, content: "归档旧记录不应注入。", scope: .core, kind: .user, archived: true, updatedAt: 300),
            makeMemoryRecord(id: 4, content: "已过期临时提醒。", scope: .shortTerm, kind: .user, updatedAt: 400, expiresAt: now - 1_000)
        ]
        let profile = IOSMemoryProfile(
            items: [.init(text: "偏好中文干脆交流，注重直给结论。", memoryIds: [1])],
            sourceVersions: ["1": 100],
            generatedAt: 150
        )

        let memoryText = try XCTUnwrap(
            CodexRealtimePromptBuilder.buildMemoryContext(
                records: records,
                profile: profile,
                runtime: nil,
                queryText: "AmberAgent 项目",
                now: now,
                maxChars: 1_500
            )
        )
        XCTAssertTrue(memoryText.contains("偏好中文干脆交流，注重直给结论。"))
        XCTAssertTrue(memoryText.contains("AmberAgent 跨端个人助理项目"))
        XCTAssertFalse(memoryText.contains("归档旧记录"))
        XCTAssertFalse(memoryText.contains("已过期临时提醒"))
        XCTAssertFalse(memoryText.contains("memory_id="), "Realtime voice memory should omit tool/citation template noise")
        XCTAssertFalse(memoryText.contains("amber-mem-cite"))
        XCTAssertLessThanOrEqual(memoryText.count, 1_500)

        let longProfile = IOSMemoryProfile(
            items: [
                .init(text: String(repeating: "偏", count: 120), memoryIds: [1]),
                .init(text: String(repeating: "项", count: 120), memoryIds: [2])
            ],
            sourceVersions: ["1": 100, "2": 200],
            generatedAt: 250
        )
        let boundedMemory = try XCTUnwrap(CodexRealtimePromptBuilder.buildMemoryContext(
            records: records, profile: longProfile, now: now, maxChars: 200
        ))
        XCTAssertTrue(boundedMemory.contains("AmberAgent 跨端个人助理项目"))
        XCTAssertLessThanOrEqual(boundedMemory.count, 200)

        let instructions = CodexRealtimePromptBuilder.buildInstructions(
            agentName: "赵匡胤",
            soulMarkdown: "豪爽大哥",
            userAddressing: "兄弟",
            memoryContext: memoryText
        )
        XCTAssertTrue(instructions.contains("【你记得的关于用户的背景与偏好】"))
        XCTAssertTrue(instructions.contains("AmberAgent 跨端个人助理项目"))

        // Global memory boundary disabled -> returns nil
        let sharedSettings = makeIsolatedSettingsStore()
        let denied = CodexRealtimePromptBuilder.resolveLocalMemoryContext(
            conversationId: UUID().uuidString.lowercased(),
            messages: [],
            sharedSettings: sharedSettings,
            allowsGlobalMemory: false,
            records: records,
            profile: profile
        )
        XCTAssertNil(denied)
    }

    // MARK: - Task 2: Unexpected Disconnect Cue, Auto-Reconnect, Flushed Context & Cancellation

    func testRealtimeRecoverableDisconnectPlaysCueAutoReconnectsWithFlushedContextAndPreservesCallState() async throws {
        let sharedSettings = makeIsolatedSettingsStore()
        var voicePrefs = sharedSettings.voiceSettings
        voicePrefs.callEngineMode = .codexRealtime
        sharedSettings.voiceSettings = voicePrefs

        let soulDefaults = UserDefaults(suiteName: "ReconnectSoul-\(UUID().uuidString)")!
        let soulStore = AgentSoulStore(userDefaults: soulDefaults, settingsStore: sharedSettings)
        soulStore.update(displayName: "赵匡胤", tagline: "豪爽宋朝大哥", soulPrompt: "称呼用户老弟，豪爽直接。", userAddressing: "老弟", source: .manual)

        let vm = ChatViewModel(settingsStore: SettingsStore(userDefaults: sharedSettings.defaults), sharedSettings: sharedSettings)
        let cueSpy = RecordingVoiceCuePlayer()

        var builtContexts: [RealtimeVoiceTransportBuildContext] = []
        var createdTransports: [ScriptedRealtimeSessionTransport] = []

        let session = VoiceCallSession(
            permissionChecker: StubRealtimePermissionChecker(granted: true),
            audioPipeline: UnusedAudioPipelineSpy(),
            cuePlayer: cueSpy,
            ttsPlayer: IOSTTSPlayer(),
            realtimeTransportFactory: { context in
                builtContexts.append(context)
                let transport = ScriptedRealtimeSessionTransport(startError: nil)
                if createdTransports.count == 1 {
                    transport.onStart = { callbacks in
                        callbacks?.onAssistantTextDelta("还有下一件事")
                        callbacks?.onUnexpectedDisconnect?("控制通道刚接通又断开", true)
                        callbacks?.onConnectionClosed?("同一条媒体通道也断开了")
                    }
                }
                createdTransports.append(transport)
                return transport
            },
            soulStore: soulStore,
            allowsGlobalMemoryProvider: { _ in false },
            reconnectBackoffSeconds: [0.02, 0.02, 0.02]
        )

        await session.startCall(viewModel: vm, sharedSettings: sharedSettings, agentDisplayName: "赵匡胤")
        XCTAssertEqual(session.phase, .listening)
        XCTAssertEqual(builtContexts.count, 1)
        XCTAssertFalse(builtContexts[0].isReconnect)
        XCTAssertTrue(builtContexts[0].instructions.contains("赵匡胤"))
        XCTAssertFalse(builtContexts[0].instructions.contains("【通话重连续聊提示】"))

        // Preserve user call state before drop: muted + immersive orb + elapsed time + in-flight user & assistant text.
        session.presentationMode = .immersiveOrb
        session.toggleMute()
        XCTAssertTrue(session.isMuted)
        session.elapsedSeconds = 35
        let convId = vm.currentConversationId?.toHexDashString()
        XCTAssertTrue(VoiceCallRuntimeRegistry.shared.isActive(forConversationId: convId))

        let initialTransport = createdTransports[0]
        let originalCallbacks = try XCTUnwrap(initialTransport.callbacks)
        let receipt = try XCTUnwrap(originalCallbacks.setCompanion?(.init(enabled: true, intervalSeconds: 0, nextInSeconds: 120)))
        let due = try XCTUnwrap(ChatToolCallParsing.jsonObject(receipt)?["nextDueAtMs"] as? Int64)
        let end = try XCTUnwrap(session.companionEndDate)
        initialTransport.callbacks?.onUserTranscriptDelta?("u_partial", "大哥帮我看看")
        initialTransport.callbacks?.onDelegationStarted?("d1")
        initialTransport.callbacks?.onUserTranscriptDelta?("u_partial", "明天行程")
        initialTransport.callbacks?.onDelegationFinished?("d1", false)
        initialTransport.callbacks?.onAssistantTextDelta("老弟你明天上午十点有个")
        initialTransport.callbacks?.onAssistantTranscriptCompleted?("我马上查", true)

        // Simulate unexpected recoverable network drop mid-sentence.
        initialTransport.callbacks?.onUnexpectedDisconnect?("实时语音网络通道已中断", true)

        // Immediately plays low "du" cue, enters .reconnecting without ending call, preserves state.
        XCTAssertEqual(cueSpy.playedTones.first, .reconnecting)
        XCTAssertEqual(session.phase, .reconnecting)
        XCTAssertTrue(session.isActive)
        XCTAssertEqual(session.elapsedSeconds, 35)
        XCTAssertEqual(session.presentationMode, .immersiveOrb)
        XCTAssertTrue(session.isMuted)
        XCTAssertTrue(VoiceCallRuntimeRegistry.shared.isActive(forConversationId: convId))
        XCTAssertTrue(session.activeStatusLine?.contains("正在重连") == true)

        // Wait for reconnect retry #2 to succeed.
        try await waitUntil(timeoutSeconds: 3.0) {
            session.phase == .listening && createdTransports.count == 3
        }

        // Verify cue sequence: .reconnecting -> .ready ("ding")
        XCTAssertEqual(cueSpy.playedTones, [.reconnecting, .ready])
        XCTAssertNil(session.activeStatusLine)
        XCTAssertEqual(session.presentationMode, .immersiveOrb)
        XCTAssertTrue(session.isMuted)
        XCTAssertGreaterThanOrEqual(session.elapsedSeconds, 35)
        XCTAssertTrue(VoiceCallRuntimeRegistry.shared.isActive(forConversationId: convId))

        // Verify rebuilt transport received flushed transcripts, reconnect continuation hint, and preserved mute state.
        let reconnectedContext = try XCTUnwrap(builtContexts.last)
        XCTAssertTrue(reconnectedContext.instructions.contains("intervalSeconds=0"))
        let stale = try XCTUnwrap(originalCallbacks.setCompanion?(.init(enabled: true, intervalSeconds: 5)))
        XCTAssertEqual(VoiceCallTool.resultStatus(stale), "stale_call")
        let status = try XCTUnwrap(createdTransports.last?.callbacks?.getCompanionStatus?())
        XCTAssertEqual(ChatToolCallParsing.jsonObject(status)?["nextDueAtMs"] as? Int64, due)
        XCTAssertEqual(ChatToolCallParsing.jsonObject(status)?["intervalSeconds"] as? Int, 0)
        XCTAssertEqual(session.companionEndDate, end)
        XCTAssertTrue(reconnectedContext.isReconnect)
        XCTAssertTrue(reconnectedContext.instructions.contains("【通话重连续聊提示】"))
        XCTAssertTrue(reconnectedContext.instructions.contains("不要重新寒暄"))
        XCTAssertTrue(reconnectedContext.initialItems.contains(where: { $0.role == .user && $0.text == "大哥帮我看看明天行程" }))
        XCTAssertTrue(reconnectedContext.initialItems.contains(where: { $0.role == .assistant && $0.text == "老弟你明天上午十点有个" }))
        XCTAssertTrue(reconnectedContext.initialItems.contains(where: { $0.role == .assistant && $0.text == "还有下一件事" }))
        XCTAssertEqual(createdTransports.last?.lastMutedValue, true)
        XCTAssertEqual(session.turnCount, 1, "A user turn flushed before delegation still counts once")

        // Verify no duplicate bubbles were written to the timeline.
        XCTAssertEqual(vm.messages.filter { $0.role == .user && $0.toText() == "大哥帮我看看明天行程" }.count, 1)
        XCTAssertEqual(vm.messages.filter { $0.role == .assistant && $0.toText() == "老弟你明天上午十点有个" }.count, 1)

        // Stale disconnect callback from the old transport must be ignored cleanly.
        initialTransport.callbacks?.onUnexpectedDisconnect?("旧通道残留回调", true)
        XCTAssertEqual(session.phase, .listening)
        XCTAssertEqual(createdTransports.count, 3)

        session.endCall()
    }

    func testRealtimeUnrecoverableDisconnectFailsImmediatelyWithoutRetry() async throws {
        let sharedSettings = makeIsolatedSettingsStore()
        var voicePrefs = sharedSettings.voiceSettings
        voicePrefs.callEngineMode = .codexRealtime
        sharedSettings.voiceSettings = voicePrefs

        let vm = ChatViewModel(settingsStore: SettingsStore(userDefaults: sharedSettings.defaults), sharedSettings: sharedSettings)
        let cueSpy = RecordingVoiceCuePlayer()
        var transports: [ScriptedRealtimeSessionTransport] = []

        let session = VoiceCallSession(
            permissionChecker: StubRealtimePermissionChecker(granted: true),
            audioPipeline: UnusedAudioPipelineSpy(),
            cuePlayer: cueSpy,
            ttsPlayer: IOSTTSPlayer(),
            realtimeTransportFactory: { _ in
                let t = ScriptedRealtimeSessionTransport(startError: nil)
                transports.append(t)
                return t
            },
            allowsGlobalMemoryProvider: { _ in false },
            reconnectBackoffSeconds: [0.02, 0.02, 0.02]
        )

        await session.startCall(viewModel: vm, sharedSettings: sharedSettings)
        XCTAssertEqual(session.phase, .listening)
        XCTAssertEqual(transports.count, 1)

        // Trigger unrecoverable 401/auth failure -> must NOT retry, must play .disconnected and fail immediately.
        transports[0].callbacks?.onUnexpectedDisconnect?("ChatGPT 语音通道登录已失效，请前往设置重新登录。", false)

        XCTAssertEqual(session.phase, .failed)
        XCTAssertFalse(session.isActive)
        XCTAssertEqual(transports.count, 1)
        XCTAssertEqual(cueSpy.playedTones, [.disconnected])
        XCTAssertEqual(session.errorMessage, "ChatGPT 语音通道登录已失效，请前往设置重新登录。")
        XCTAssertFalse(VoiceCallRuntimeRegistry.shared.isActive(forConversationId: vm.currentConversationId?.toHexDashString()))
    }

    func testRealtimeHangupDuringReconnectCancelsImmediatelyAndExhaustedRetriesFailWithDisconnectedCue() async throws {
        let sharedSettings = makeIsolatedSettingsStore()
        var voicePrefs = sharedSettings.voiceSettings
        voicePrefs.callEngineMode = .codexRealtime
        sharedSettings.voiceSettings = voicePrefs

        let vm = ChatViewModel(settingsStore: SettingsStore(userDefaults: sharedSettings.defaults), sharedSettings: sharedSettings)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = IOSConversationStore(baseDirectory: directory)
        await store.bootstrap()
        vm.conversationStore = store
        vm.reloadFromStore()
        let conversationID = try XCTUnwrap(vm.currentConversationId?.toHexDashString())

        // Part A: End through the tool during reconnect, including its default graceful mode.
        let cancelCueSpy = RecordingVoiceCuePlayer()
        var cancelTransports: [ScriptedRealtimeSessionTransport] = []
        let cancelSession = VoiceCallSession(
            permissionChecker: StubRealtimePermissionChecker(granted: true),
            audioPipeline: UnusedAudioPipelineSpy(),
            cuePlayer: cancelCueSpy,
            ttsPlayer: IOSTTSPlayer(),
            realtimeTransportFactory: { _ in
                let t = ScriptedRealtimeSessionTransport(startError: nil)
                cancelTransports.append(t)
                return t
            },
            allowsGlobalMemoryProvider: { _ in false },
            reconnectBackoffSeconds: [0.05, 0.05, 0.05]
        )

        await cancelSession.startCall(viewModel: vm, sharedSettings: sharedSettings)
        XCTAssertEqual(cancelSession.phase, .listening)
        cancelTransports[0].callbacks?.onUnexpectedDisconnect?("网络闪断", true)
        XCTAssertEqual(cancelSession.phase, .reconnecting)
        XCTAssertEqual(cancelCueSpy.playedTones, [.reconnecting])

        _ = cancelSession.endFromTool(
            conversationID: conversationID, expectedEpoch: cancelSession.toolEpoch(for: conversationID), immediate: false
        )
        XCTAssertEqual(cancelSession.phase, .ended)
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(cancelTransports.count, 1, "Tool hangup must cancel pending retry immediately")
        XCTAssertFalse(VoiceCallRuntimeRegistry.shared.isActive(forConversationId: vm.currentConversationId?.toHexDashString()))

        await cancelSession.startCall(viewModel: vm, sharedSettings: sharedSettings)
        cancelTransports.last?.callbacks?.onUnexpectedDisconnect?("网络闪断", true)
        NotificationCenter.default.post(
            name: AVAudioSession.interruptionNotification, object: nil,
            userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue]
        )
        XCTAssertEqual(cancelSession.phase, .failed)
        NotificationCenter.default.post(
            name: AVAudioSession.interruptionNotification, object: nil,
            userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.ended.rawValue]
        )
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(cancelTransports.count, 2)

        // Part B: Exhaust all 3 reconnect retries -> plays .reconnecting then .disconnected and enters .failed.
        let exhaustCueSpy = RecordingVoiceCuePlayer()
        var exhaustTransports: [ScriptedRealtimeSessionTransport] = []
        let exhaustSession = VoiceCallSession(
            permissionChecker: StubRealtimePermissionChecker(granted: true),
            audioPipeline: UnusedAudioPipelineSpy(),
            cuePlayer: exhaustCueSpy,
            ttsPlayer: IOSTTSPlayer(),
            realtimeTransportFactory: { _ in
                let isInitial = exhaustTransports.isEmpty
                let t = ScriptedRealtimeSessionTransport(
                    startError: isInitial ? nil : CodexRealtimeError.webRTCFailure("仍无法连接网络")
                )
                exhaustTransports.append(t)
                return t
            },
            allowsGlobalMemoryProvider: { _ in false },
            reconnectBackoffSeconds: [0.01, 0.01, 0.01]
        )

        await exhaustSession.startCall(viewModel: vm, sharedSettings: sharedSettings)
        XCTAssertEqual(exhaustSession.phase, .listening)
        exhaustSession.presentationMode = .immersiveOrb
        exhaustTransports[0].callbacks?.onUnexpectedDisconnect?("实时语音网络通道已中断", true)

        try await waitUntil(timeoutSeconds: 3.0) {
            exhaustSession.phase == .failed
        }

        XCTAssertEqual(exhaustTransports.count, 4, "1 initial + 3 reconnect attempts")
        XCTAssertEqual(exhaustCueSpy.playedTones, [.reconnecting, .disconnected])
        XCTAssertEqual(exhaustSession.presentationMode, .inlineTalkBar)
        XCTAssertTrue(exhaustSession.errorMessage?.contains("仍无法连接网络") == true)
        XCTAssertFalse(VoiceCallRuntimeRegistry.shared.isActive(forConversationId: vm.currentConversationId?.toHexDashString()))
    }

    // MARK: - Task 1: Single User Message Per Speaking Turn Across Distinct Chunk IDs & Mismatched turn.done ID

    func testRealtimeUserTranscriptDeltasWithDistinctChunkIdsAndTurnDonePersistSingleUserMessage() async throws {
        let sharedSettings = makeIsolatedSettingsStore()
        let vm = ChatViewModel(settingsStore: SettingsStore(userDefaults: sharedSettings.defaults), sharedSettings: sharedSettings)

        let creds = CodexRealtimeCredentials(accessToken: "tok", accountId: "acct", providerId: "codex-1")
        let answerSDP = "v=0\r\no=- 1 1 IN IP4 127.0.0.1\r\ns=-\r\nt=0 0\r\n"
        let okResponse = HTTPURLResponse(
            url: CodexRealtimeWireProtocol.makeCreateCallURL(),
            statusCode: 201,
            httpVersion: "HTTP/1.1",
            headerFields: ["Location": "https://chatgpt.com/backend-api/codex/realtime/calls/rtc_frag_01"]
        )!
        let fakeSocket = FakeWebSocketConnection()
        let signalingClient = CodexRealtimeSignalingClient(
            credentialProvider: StubCredentialProvider(result: .success(creds)),
            httpTransport: StubHTTPTransport(responses: [(Data(answerSDP.utf8), okResponse)]),
            webSocketConnector: ScriptedWebSocketConnector(outcomes: [.success(fakeSocket)])
        )
        let transport = CodexRealtimeVoiceTransport(
            signalingClient: signalingClient,
            peerEngine: StubRealtimePeerEngine(failFirstDirectFalse: false),
            delegationExecutor: StubDelegationExecutor(resultText: ""),
            voice: .cove,
            instructions: "test"
        )
        let session = VoiceCallSession(
            permissionChecker: StubRealtimePermissionChecker(granted: true),
            audioPipeline: UnusedAudioPipelineSpy(),
            ttsPlayer: IOSTTSPlayer(),
            transportFactory: { transport }
        )

        await session.startCall(viewModel: vm, sharedSettings: sharedSettings)
        XCTAssertEqual(session.phase, .listening)

        // Turn 1: per-character input_transcript.added chunks with distinct item IDs + turn.done with different turn ID.
        fakeSocket.pushIncoming(#"{"type":"input_transcript.added","item":{"id":"c1","text":"我"}}"#)
        fakeSocket.pushIncoming(#"{"type":"input_transcript.added","item":{"id":"c2","text":"到"}}"#)
        fakeSocket.pushIncoming(#"{"type":"input_transcript.added","item":{"id":"c3","text":"家"}}"#)
        fakeSocket.pushIncoming(#"{"type":"input_transcript.added","item":{"id":"c4","text":"了"}}"#)
        try await waitUntil { session.liveUserTranscript == "我到家了" }

        fakeSocket.pushIncoming(#"{"type":"turn.done","turn":{"id":"turn_1","role":"user","transcript":"我到家了"}}"#)
        try await waitUntil { session.turnCount == 1 }

        // Turn 2: distinct chunk IDs + turn.done with mismatched turn ID and empty transcript (must join buffered chunks).
        fakeSocket.pushIncoming(#"{"type":"input_transcript.added","item":{"id":"c5","text":"进"}}"#)
        fakeSocket.pushIncoming(#"{"type":"input_transcript.added","item":{"id":"c6","text":"屋"}}"#)
        fakeSocket.pushIncoming(#"{"type":"input_transcript.added","item":{"id":"c7","text":"了"}}"#)
        try await waitUntil { session.liveUserTranscript == "进屋了" }

        fakeSocket.pushIncoming(#"{"type":"turn.done","turn":{"id":"turn_2","role":"user","transcript":""}}"#)
        try await waitUntil { session.turnCount == 2 }

        // An empty assistant done can name the last chunk or a separate turn.
        fakeSocket.pushIncoming(#"{"type":"output_transcript.added","item":{"id":"a1","text":"客"}}"#)
        fakeSocket.pushIncoming(#"{"type":"output_transcript.added","item":{"id":"a2","text":"厅"}}"#)
        fakeSocket.pushIncoming(#"{"type":"turn.done","turn":{"id":"a2","role":"assistant","transcript":""}}"#)
        fakeSocket.pushIncoming(#"{"type":"output_transcript.added","item":{"text":"亮"}}"#)
        fakeSocket.pushIncoming(#"{"type":"output_transcript.added","item":{"id":"a4","text":"了"}}"#)
        fakeSocket.pushIncoming(#"{"type":"turn.done","turn":{"id":"next","role":"assistant","transcript":""}}"#)
        try await waitUntil { vm.messages.filter { $0.role == .assistant }.count == 2 }
        XCTAssertEqual(vm.messages.filter { $0.role == .assistant }.map { $0.toText() }, ["客厅", "亮了"])

        // User completion can lag behind the spoken reply. Preserve order and correct the first row.
        fakeSocket.pushIncoming(#"{"type":"input_transcript.added","item":{"text":"再见"}}"#)
        fakeSocket.pushIncoming(#"{"type":"turn.done","turn":{"id":"bye","role":"assistant","transcript":"晚安"}}"#)
        fakeSocket.pushIncoming(#"{"type":"turn.done","turn":{"id":"last-user","role":"user","transcript":"明天再见"}}"#)
        try await waitUntil { vm.messages.contains { $0.toText() == "明天再见" } }
        XCTAssertEqual(vm.messages.suffix(2).map { $0.toText() }, ["明天再见", "晚安"])
        XCTAssertEqual(session.turnCount, 3)

        // Missing user.done leaves a correctable row. A new input after the reply starts a new turn.
        fakeSocket.pushIncoming(#"{"type":"input_transcript.added","item":{"text":"上句话"}}"#)
        fakeSocket.pushIncoming(#"{"type":"turn.done","turn":{"id":"respond","role":"assistant","transcript":"听见了"}}"#)
        fakeSocket.pushIncoming(#"{"type":"input_transcript.added","item":{"text":"下一句"}}"#)
        try await waitUntil { session.liveUserTranscript == "下一句" }

        session.elapsedSeconds = 15
        session.endCall()

        let userTexts = vm.messages.filter { $0.role == .user }.map { $0.toText() }
        XCTAssertEqual(userTexts, ["我到家了", "进屋了", "明天再见", "上句话", "下一句"])
    }

    // MARK: - Task 2: Voice Call Summary Card, Timeline Folding, Reconnect Continuity, Context & Persistence

    func testVoiceCallFoldsSpokenTurnsIntoSingleSummaryCardKeepsDelegationReplyVisibleAndPreservesModelContext() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("VoiceCardTest-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let store = IOSConversationStore(baseDirectory: directory)
        await store.bootstrap()
        let sharedSettings = makeIsolatedSettingsStore()
        var voicePrefs = sharedSettings.voiceSettings
        voicePrefs.callEngineMode = .codexRealtime
        sharedSettings.voiceSettings = voicePrefs

        let vm = ChatViewModel(settingsStore: SettingsStore(userDefaults: sharedSettings.defaults), sharedSettings: sharedSettings)
        vm.conversationStore = store
        vm.reloadFromStore()

        // Existing legacy bubble prior to the call must remain visible and untouched.
        vm.appendRealtimeVoiceTranscriptMessage(role: .user, text: "旧气泡保持原样")

        var transports: [ScriptedRealtimeSessionTransport] = []
        let session = VoiceCallSession(
            permissionChecker: StubRealtimePermissionChecker(granted: true),
            audioPipeline: UnusedAudioPipelineSpy(),
            cuePlayer: RecordingVoiceCuePlayer(),
            ttsPlayer: IOSTTSPlayer(),
            realtimeTransportFactory: { _ in
                let t = ScriptedRealtimeSessionTransport(startError: nil)
                transports.append(t)
                return t
            },
            allowsGlobalMemoryProvider: { _ in false },
            reconnectBackoffSeconds: [0.01, 0.01]
        )

        let initialOwner = IOSPhoneControlController.shared.ownerRunID
        let initialPhase = IOSPhoneControlController.shared.phase
        await session.startCall(viewModel: vm, sharedSettings: sharedSettings)
        XCTAssertEqual(session.phase, .listening)
        XCTAssertEqual(IOSPhoneControlController.shared.ownerRunID, initialOwner)
        XCTAssertEqual(IOSPhoneControlController.shared.phase, initialPhase)
        let firstTransport = try XCTUnwrap(transports.first)

        // Turn 1: user speaks in per-character chunks with distinct IDs + assistant speaks long reply (> 48 chars to verify preview truncation).
        let longReply = "辛苦啦，我已经把你今晚要看的全部资料、待办清单以及明天上午产品评审的会议提醒都仔细整理好了，你可以先喝口水休息一下再慢慢看。"
        firstTransport.callbacks?.onUserTranscriptDelta?("c1", "我")
        firstTransport.callbacks?.onUserTranscriptDelta?("c2", "到")
        firstTransport.callbacks?.onUserTranscriptDelta?("c3", "家")
        firstTransport.callbacks?.onUserTranscriptDelta?("c4", "了")
        XCTAssertEqual(session.liveUserTranscript, "我到家了")
        firstTransport.callbacks?.onUserTurnCompleted?("turn_1", "我到家了")
        firstTransport.callbacks?.onAssistantTranscriptDelta?(longReply, false)
        firstTransport.callbacks?.onAssistantTranscriptCompleted?(longReply, false)

        // Turn 2: user triggers main-brain delegation -> formal reply bubble stays visible in main timeline.
        firstTransport.callbacks?.onUserTranscriptDelta?("c5", "帮我查明天北京天气")
        firstTransport.callbacks?.onDelegationStarted?("del_1")
        vm.appendRealtimeVoiceTranscriptMessage(role: .assistant, text: "【天气】明天北京晴，12°C–22°C。")
        firstTransport.callbacks?.onDelegationFinished?("del_1", true)
        firstTransport.callbacks?.onUserTurnCompleted?("turn_2", "帮我查明天北京天气")
        // The actual spoken summary stays in the card, separate from the visible written reply.
        firstTransport.callbacks?.onAssistantTranscriptDelta?("明天北京晴天。", false)
        firstTransport.callbacks?.onAssistantTranscriptCompleted?("明天北京晴天。", false)

        // Mid-call recoverable disconnect + auto-reconnect must keep the same call ID and single card.
        firstTransport.callbacks?.onUnexpectedDisconnect?("网络闪断", true)
        try await waitUntil(timeoutSeconds: 3.0) {
            session.phase == .listening && transports.count == 2
        }

        // Turn 3 (after reconnect): another spoken exchange.
        let secondTransport = try XCTUnwrap(transports.last)
        secondTransport.callbacks?.onUserTranscriptDelta?("c6", "进")
        secondTransport.callbacks?.onUserTranscriptDelta?("c7", "屋")
        secondTransport.callbacks?.onUserTranscriptDelta?("c8", "了")
        secondTransport.callbacks?.onUserTurnCompleted?("turn_3", "")
        secondTransport.callbacks?.onAssistantTranscriptDelta?("好的，早点休息。", false)
        secondTransport.callbacks?.onAssistantTranscriptCompleted?("好的，早点休息。", false)

        // End call -> writes ONE summary card covering all 3 turns across reconnect.
        session.elapsedSeconds = 85
        session.endCall()

        // 1. Main timeline visibility: legacy bubble + 1 formal delegation reply + 1 summary card (ZERO spoken transcript bubbles).
        let visibleMessages = vm.messages.filter {
            ChatMessageProjector.isVisibleInTimeline($0)
                && NativeTimelineMessageFacts(message: $0).isVisibleInTimeline
        }
        XCTAssertEqual(visibleMessages.count, 3)
        XCTAssertEqual(visibleMessages[0].toText(), "旧气泡保持原样")
        XCTAssertEqual(visibleMessages[1].toText(), "【天气】明天北京晴，12°C–22°C。")
        XCTAssertEqual(visibleMessages[2].toText(), "📞 语音通话 · 01:25")

        // 2. Summary card metadata: duration, turn count, truncated 2-line preview.
        let card = try XCTUnwrap(ChatVoiceCallMetadata.summaryCard(for: visibleMessages[2]))
        XCTAssertEqual(card.durationSeconds, 85)
        XCTAssertEqual(card.formattedDuration, "01:25")
        XCTAssertEqual(card.turnCount, 3)
        XCTAssertEqual(card.previewLines.count, 2)
        XCTAssertEqual(card.previewLines[0], VoiceCallSummaryPreviewLine(speaker: .user, text: "我到家了"))
        XCTAssertEqual(card.previewLines[1].speaker, .assistant)
        XCTAssertTrue(card.previewLines[1].text.hasSuffix("…"))
        XCTAssertLessThanOrEqual(card.previewLines[1].text.count, 48)

        // 3. Card detail sheet entries: all N turns across reconnect in chronological order.
        let detailEntries = ChatVoiceCallMetadata.transcriptEntries(forCallId: card.callId, in: vm.messages)
        XCTAssertEqual(detailEntries.map(\.text), [
            "我到家了",
            longReply,
            "帮我查明天北京天气",
            "明天北京晴天。",
            "进屋了",
            "好的，早点休息。"
        ])
        XCTAssertEqual(detailEntries.map(\.isUser), [true, false, true, false, true, false])

        // 4. Subsequent text conversation context still includes all spoken transcripts.
        let contextMessages = vm.messagesByInjectingRuntimeContext(vm.messages)
        let contextTexts = contextMessages.map {
            $0.role == .user ? ChatRuntimeContextBuilder.realUserText(of: $0) : $0.toText()
        }
        XCTAssertTrue(contextTexts.contains("我到家了"))
        XCTAssertTrue(contextTexts.contains(longReply))
        XCTAssertTrue(contextTexts.contains("帮我查明天北京天气"))
        XCTAssertTrue(contextTexts.contains("进屋了"))
        XCTAssertTrue(contextTexts.contains("好的，早点休息。"))
        XCTAssertTrue(contextTexts.contains("【天气】明天北京晴，12°C–22°C。"))

        // 5. Persistence round-trip via IOSConversationStore preserves card & hidden transcripts without new tables.
        _ = await vm.persistMessages(conversationId: vm.currentConversationId)
        vm.reloadFromStore()
        let reloadedCardMessage = try XCTUnwrap(vm.messages.last(where: ChatMessageProjector.isVoiceCallSummaryCard))
        let reloadedCard = try XCTUnwrap(ChatVoiceCallMetadata.summaryCard(for: reloadedCardMessage))
        XCTAssertEqual(reloadedCard, card)
        let timeline = NativeTimelineProjector.build(messages: vm.messages, event: .conversationLoaded)
        XCTAssertEqual(timeline.entries.compactMap(\.voiceCallCard), [card])
        XCTAssertEqual(timeline.entries.filter { $0.kind == .message }.count, 3)
        let reloadedEntries = ChatVoiceCallMetadata.transcriptEntries(forCallId: reloadedCard.callId, in: vm.messages)
        XCTAssertEqual(reloadedEntries.map(\.text), detailEntries.map(\.text))
        XCTAssertEqual(vm.messages.filter(ChatMessageProjector.isVisibleInTimeline).count, 3)
    }

    func testImportedMacSummaryKeepsItsOriginalPreview() throws {
        let plain = UIMessagePart.Text(text: "📞 语音通话 · 00:08", metadata: nil)
        let part = IosToolOutputJsonBridge.shared.mergeTextMetadata(part: plain, updates: [
            "amber.voice_call_id": "old-mac-call", "amber.voice_call_kind": "summary",
            "amber.voice_call_duration_seconds": "8", "amber.voice_call_turn_count": "1",
            "amber.voice_call_preview": #"[{"role":"user","text":"到家了"}]"#
        ])
        let message = UIMessage(id: KotlinUuid.companion.random(), role: .assistant, parts: [part], annotations: [],
                                createdAt: chatNowLocalDateTime(), finishedAt: nil, modelId: nil, usage: nil, translation: nil)
        let card = try XCTUnwrap(NativeTimelineMessageFacts(message: message).voiceCallCard)
        XCTAssertEqual(card.previewLines, [VoiceCallSummaryPreviewLine(speaker: .user, text: "到家了")])
        XCTAssertEqual(card.formattedDuration, "00:08")

        let spokenPart = IosToolOutputJsonBridge.shared.textPart(text: "新通话的口播",
            metadata: ChatVoiceCallMetadata.makeTranscriptMetadata(callId: "new-call"))
        let spoken = UIMessage(id: KotlinUuid.companion.random(), role: .assistant, parts: [spokenPart], annotations: [],
                               createdAt: chatNowLocalDateTime(), finishedAt: nil, modelId: nil, usage: nil, translation: nil)
        let projection = NativeTimelineProjector.build(messages: [message, spoken], event: .assistantStreamDelta)
        let rows = projection.entries.filter { $0.kind == .message }
        XCTAssertEqual(rows.compactMap(\.voiceCallCard), [card])
        XCTAssertFalse(try XCTUnwrap(rows.first).isStreaming)
    }

    // MARK: - Helpers

    private func makeMemoryRecord(
        id: Int32,
        content: String,
        scope: MemoryScope,
        kind: MemoryKind,
        pinned: Bool = false,
        archived: Bool = false,
        updatedAt: Int64 = 0,
        expiresAt: Int64? = nil
    ) -> MemoryRecord {
        MemoryRecord(
            id: id,
            content: content,
            scope: scope,
            kind: kind,
            assistantId: scope == .longTerm ? "__long_term__" : "__global__",
            sourceConversationId: nil,
            sourceMessageIds: [],
            supersedesIds: [],
            expiresAt: expiresAt.map { KotlinLong(value: $0) },
            confidence: 1.0,
            pinned: pinned,
            archived: archived,
            createdAt: updatedAt,
            updatedAt: updatedAt,
            lastUsedAt: nil,
            topicTitle: nil,
            memberIds: [],
            lastReinforcedAt: nil
        )
    }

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
    private(set) var requests: [URLRequest] = []
    private var queue: [(Data, HTTPURLResponse)]
    init(responses: [(Data, HTTPURLResponse)]) {
        self.queue = responses
    }
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        requests.append(request)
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
    var onAudioInterruptionChanged: ((Bool) -> Void)?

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
        onStatus("正在调用主脑工具…")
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

@MainActor
private final class RecordingVoiceCuePlayer: VoiceCallCuePlaying {
    var playedTones: [VoiceCallCueTone] = []
    var stopCount = 0

    func play(_ tone: VoiceCallCueTone) {
        playedTones.append(tone)
    }

    func stop() {
        stopCount += 1
    }
}

@MainActor
private final class ScriptedRealtimeSessionTransport: VoiceCallTransport {
    let transportName = "scripted-realtime"
    let handlesFullDuplexAudio = true

    private let startError: Error?
    var onStart: ((VoiceCallTransportCallbacks?) -> Void)?
    var callbacks: VoiceCallTransportCallbacks?
    var lastMutedValue: Bool?
    var stopCount = 0

    init(startError: Error?) {
        self.startError = startError
    }

    func attach(callbacks: VoiceCallTransportCallbacks) {
        self.callbacks = callbacks
    }

    func start() async throws {
        onStart?(callbacks)
        if let startError {
            throw startError
        }
    }

    func submitUserUtterance(_ text: String) async throws {}
    func setInputMuted(_ muted: Bool) { lastMutedValue = muted }
    func cancelCurrentTurn() {}
    func stop() { stopCount += 1 }
}
