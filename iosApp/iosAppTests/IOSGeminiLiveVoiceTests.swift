import Foundation
import XCTest
@preconcurrency import Shared
@testable import iosApp

@MainActor
final class IOSGeminiLiveVoiceTests: XCTestCase {
    private func makeIsolatedSettingsStore() -> IOSSharedSettingsStore {
        let suite = "GeminiLiveVoiceTest-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        var memory: [String: String] = [:]
        return IOSSharedSettingsStore(
            userDefaults: defaults,
            loadCredential: { memory[$0] },
            storeCredential: { k, v in memory[k] = v; return true },
            deleteCredential: { k in memory.removeValue(forKey: k); return true }
        )
    }

    // MARK: - 1. Wire Protocol & Strict No-Deprecated-Media Compliance

    func testWebSocketURLSupportsOfficialAndCustomProxyBaseURLs() throws {
        let official = try XCTUnwrap(GeminiLiveWireProtocol.webSocketURL(
            baseUrl: "https://generativelanguage.googleapis.com/v1beta",
            apiKey: "AIza-test-key"
        ))
        XCTAssertEqual(official.scheme, "wss")
        XCTAssertEqual(official.host, "generativelanguage.googleapis.com")
        XCTAssertEqual(official.path, "/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent")
        XCTAssertEqual(URLComponents(url: official, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "key" })?.value, "AIza-test-key")

        let proxy = try XCTUnwrap(GeminiLiveWireProtocol.webSocketURL(
            baseUrl: "https://relay.example.com/gemini%2Fedge/v1beta/?key=stale&channel=voice#fragment",
            apiKey: "proxy-key-123"
        ))
        XCTAssertEqual(proxy.scheme, "wss")
        XCTAssertEqual(proxy.host, "relay.example.com")
        let components = try XCTUnwrap(URLComponents(url: proxy, resolvingAgainstBaseURL: false))
        XCTAssertEqual(components.percentEncodedPath, "/gemini%2Fedge/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent")
        XCTAssertNil(components.fragment)
        XCTAssertEqual(components.queryItems?.first(where: { $0.name == "channel" })?.value, "voice")
        XCTAssertEqual(URLComponents(url: proxy, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "key" })?.value, "proxy-key-123")
    }

    func testSetupAndRealtimeMessagesUseStrictGeminiLiveProtocolWithoutDeprecatedMedia() throws {
        XCTAssertEqual(GeminiLiveVoice.allCases.map(\.rawValue), [
            "Fola", "Kore", "Puck", "Charon", "Fenrir", "Aoede", "Leda", "Zephyr", "Orus"
        ])

        let setupObj = GeminiLiveWireProtocol.buildSetupMessage(
            model: GeminiLiveModel.standard.rawValue,
            voice: .aoede,
            instructions: "你是 Amber。",
            resumptionHandle: "handle-abc"
        )
        let setup = try XCTUnwrap(setupObj["setup"] as? [String: Any])
        XCTAssertEqual(setup["model"] as? String, "models/gemini-live-1")

        let genConfig = try XCTUnwrap(setup["generationConfig"] as? [String: Any])
        XCTAssertEqual(genConfig["responseModalities"] as? [String], ["AUDIO"])
        let speechConfig = try XCTUnwrap(genConfig["speechConfig"] as? [String: Any])
        let voiceConfig = try XCTUnwrap(speechConfig["voiceConfig"] as? [String: Any])
        let prebuilt = try XCTUnwrap(voiceConfig["prebuiltVoiceConfig"] as? [String: Any])
        XCTAssertEqual(prebuilt["voiceName"] as? String, "Aoede")

        let resumption = try XCTUnwrap(setup["sessionResumption"] as? [String: Any])
        XCTAssertEqual(resumption["handle"] as? String, "handle-abc")

        let tools = try XCTUnwrap(setup["tools"] as? [[String: Any]])
        let decls = try XCTUnwrap(tools.first?["functionDeclarations"] as? [[String: Any]])
        let companionTool = try XCTUnwrap(decls.first { $0["name"] as? String == VoiceCompanionRequest.name })
        let companionDesc = try XCTUnwrap(companionTool["description"] as? String)
        XCTAssertTrue(companionDesc.contains("主动陪伴开关"))
        XCTAssertTrue(companionDesc.contains("话筒"))
        XCTAssertFalse(companionDesc.contains("必须"))
        XCTAssertFalse(companionDesc.contains("严禁"))
        let companionParams = try XCTUnwrap((companionTool["parameters"] as? [String: Any])?["properties"] as? [String: [String: Any]])
        XCTAssertNotNil(companionParams["enabled"]?["description"] as? String)
        XCTAssertNotNil(companionParams["durationMinutes"]?["description"] as? String)
        XCTAssertNotNil(companionParams["contextHint"]?["description"] as? String)
        let statusTool = try XCTUnwrap(decls.first { $0["name"] as? String == VoiceCompanionRequest.statusToolName })
        XCTAssertNotNil(statusTool["description"] as? String)
        let sendToChatTool = try XCTUnwrap(decls.first { $0["name"] as? String == VoiceSendToChatRequest.name })
        XCTAssertNotNil(sendToChatTool["description"] as? String)
        let sendToChatParams = try XCTUnwrap(sendToChatTool["parameters"] as? [String: Any])
        let sendToChatProps = try XCTUnwrap(sendToChatParams["properties"] as? [String: [String: Any]])
        XCTAssertNotNil(sendToChatProps["content"]?["description"] as? String)
        XCTAssertNotNil(sendToChatProps["title"]?["description"] as? String)
        XCTAssertEqual(sendToChatParams["required"] as? [String], ["content"])
        let remote = GeminiLiveWireProtocol.buildSetupMessage(instructions: "", supportsSendToChat: false)
        let remoteSetup = try XCTUnwrap(remote["setup"] as? [String: Any])
        let remoteTools = try XCTUnwrap(remoteSetup["tools"] as? [[String: Any]])
        let remoteDecls = try XCTUnwrap(remoteTools.first?["functionDeclarations"] as? [[String: Any]])
        XCTAssertFalse(remoteDecls.contains { $0["name"] as? String == VoiceSendToChatRequest.name })
        let delegateTool = try XCTUnwrap(decls.first)
        XCTAssertEqual(delegateTool["name"] as? String, "delegate_to_main_brain")
        XCTAssertEqual(delegateTool["behavior"] as? String, "NON_BLOCKING")

        let extended = GeminiLiveWireProtocol.buildToolResponseMessage(
            callId: "thinking-tool", resultText: "ok", model: .extendedThinking
        )
        let result = try XCTUnwrap(extended["toolResponse"] as? [String: Any])
        let responses = try XCTUnwrap(result["functionResponses"] as? [[String: Any]])
        XCTAssertNil(responses.first?["scheduling"])

        // Verify realtimeInput.audio & realtimeInput.text NEVER use deprecated `media` field
        let audioMsg = GeminiLiveWireProtocol.buildRealtimeAudioMessage(pcm16kData: Data([0x01, 0x02, 0x03, 0x04]))
        let rtAudio = try XCTUnwrap(audioMsg["realtimeInput"] as? [String: Any])
        XCTAssertNil(rtAudio["media"], "Deprecated realtimeInput.media must never be emitted")
        let audioBlob = try XCTUnwrap(rtAudio["audio"] as? [String: Any])
        XCTAssertEqual(audioBlob["mimeType"] as? String, "audio/pcm;rate=16000")
        XCTAssertEqual(audioBlob["data"] as? String, Data([0x01, 0x02, 0x03, 0x04]).base64EncodedString())

        let textMsg = GeminiLiveWireProtocol.buildRealtimeTextMessage("帮我查明天上海天气")
        let rtText = try XCTUnwrap(textMsg["realtimeInput"] as? [String: Any])
        XCTAssertNil(rtText["media"])
        XCTAssertEqual(rtText["text"] as? String, "帮我查明天上海天气")
    }

    // MARK: - 2. Non-Blocking Delegation Bridge, Barge-In & GoAway Silent Reconnect

    func testTransportBridgesNonBlockingDelegationAndPerformsSilentGoAwayHandoff() async throws {
        var createdSockets: [MockGeminiLiveSocket] = []
        let audioEngine = MockGeminiLiveAudioEngine()
        let delegationExecutor = MockGeminiDelegationExecutor()

        let settings = makeIsolatedSettingsStore()
        try settings.saveGeminiLiveConfiguration(apiKey: "test-key", baseUrl: "https://example.test/gemini")
        let transport = GeminiLiveVoiceTransport(
            configurationProvider: { settings.resolvedGeminiLiveConfiguration() },
            delegationExecutor: delegationExecutor,
            voice: .kore,
            model: .standard,
            instructions: "你是 Amber",
            initialItems: [.init(role: .user, text: "之前聊到北京出差")],
            webSocketFactory: {
                let sock = MockGeminiLiveSocket()
                sock.acknowledgeSetupImmediately = createdSockets.isEmpty
                createdSockets.append(sock)
                return sock
            },
            audioEngine: audioEngine
        )

        var assistantDeltas: [String] = []
        var completedUserTurns: [String] = []
        var unexpectedDisconnects: [String] = []
        transport.attach(callbacks: VoiceCallTransportCallbacks(
            onAssistantTextDelta: { assistantDeltas.append($0) },
            onAssistantTurnCompleted: {},
            onAssistantTurnFailed: { _ in },
            onStatusChanged: { _, _ in },
            onUserTurnCompleted: { _, text in completedUserTurns.append(text) },
            onUnexpectedDisconnect: { reason, _ in unexpectedDisconnects.append(reason) }
        ))

        try await transport.start()
        let firstSocket = try XCTUnwrap(createdSockets.first)
        XCTAssertTrue(audioEngine.started)
        XCTAssertEqual(firstSocket.connectedURL?.host, "example.test")
        XCTAssertEqual(firstSocket.connectedHeaders["x-goog-api-key"], "test-key")
        let setup = try XCTUnwrap(firstSocket.sentObjects.first?["setup"] as? [String: Any])
        XCTAssertNil(setup["historyConfig"])
        let instruction = try XCTUnwrap(setup["systemInstruction"] as? [String: [[String: String]]])
        XCTAssertTrue(instruction["parts"]?.first?["text"]?.contains("之前聊到北京出差") == true)
        XCTAssertFalse(firstSocket.sentObjects.contains { $0["clientContent"] != nil })

        try await transport.sendProactive("刚才有结果了。")
        let proactive = try XCTUnwrap(firstSocket.sentObjects.last?["clientContent"] as? [String: Any])
        XCTAssertEqual(proactive["turnComplete"] as? Bool, true)
        let turns = try XCTUnwrap(proactive["turns"] as? [[String: Any]])
        XCTAssertEqual((turns.first?["parts"] as? [[String: String]])?.first?["text"], "刚才有结果了。")

        // 1. Server sends PCM 24kHz audio + outputTranscription + interrupted -> flushes audio
        let pcm24k = Data([0x10, 0x00, 0x20, 0x00])
        firstSocket.emitJSON([
            "serverContent": [
                "inputTranscription": ["text": "帮我查一下明天天气", "finished": true],
                "outputTranscription": ["text": "好嘞，我让主脑查一下", "finished": false],
                "modelTurn": [
                    "parts": [
                        [
                            "inlineData": [
                                "mimeType": "audio/pcm;rate=24000",
                                "data": pcm24k.base64EncodedString()
                            ]
                        ]
                    ]
                ]
            ]
        ])
        XCTAssertEqual(completedUserTurns, ["帮我查一下明天天气"])
        XCTAssertEqual(audioEngine.enqueuedPCM, [pcm24k])
        XCTAssertEqual(assistantDeltas, ["好嘞，我让主脑查一下"])

        firstSocket.emitJSON(["serverContent": ["interrupted": true]])
        XCTAssertEqual(audioEngine.flushCount, 1)

        // 2. Non-blocking toolCall -> AmberMainBrainDelegationExecutor -> toolResponse
        delegationExecutor.nextResult = CodexRealtimeDelegationOutcome(text: "明天上海晴转多云，22度。")
        delegationExecutor.holdNextResult = true
        firstSocket.emitJSON([
            "toolCall": [
                "functionCalls": [
                    [
                        "id": "call-weather-1",
                        "name": "delegate_to_main_brain",
                        "args": ["task": "查询明天上海天气"]
                    ]
                ]
            ]
        ])
        try await Task.sleep(nanoseconds: 50_000_000)
        firstSocket.emitJSON(["goAway": ["timeLeft": "4s"]])
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertEqual(createdSockets.count, 1, "GoAway must wait for the in-flight tool")
        try XCTUnwrap(delegationExecutor.heldResult).resume()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(createdSockets.count, 1, "GoAway must wait for a checkpoint after the tool response")
        XCTAssertEqual(delegationExecutor.executedPrompts, ["查询明天上海天气"])
        let toolRespMsg = try XCTUnwrap(firstSocket.sentObjects.last { $0["toolResponse"] != nil })
        let toolResp = try XCTUnwrap(toolRespMsg["toolResponse"] as? [String: Any])
        let fnResponses = try XCTUnwrap(toolResp["functionResponses"] as? [[String: Any]])
        XCTAssertEqual(fnResponses.first?["id"] as? String, "call-weather-1")
        XCTAssertEqual(fnResponses.first?["name"] as? String, "delegate_to_main_brain")
        let responseBody = try XCTUnwrap(fnResponses.first?["response"] as? [String: Any])
        XCTAssertEqual(responseBody["result"] as? String, "明天上海晴转多云，22度。")

        // 3. sessionResumptionUpdate + goAway -> silent reconnect with saved handle, zero disconnect error
        firstSocket.emitJSON([
            "sessionResumptionUpdate": [
                "newHandle": "resume-token-999",
                "resumable": true
            ]
        ])
        XCTAssertEqual(transport.sessionResumptionHandle, "resume-token-999")

        try await Task.sleep(for: .milliseconds(170))
        XCTAssertEqual(createdSockets.count, 2, "goAway should open a fresh replacement socket proactively")
        let secondSocket = createdSockets[1]
        let secondSetup = try XCTUnwrap(secondSocket.sentObjects.first?["setup"] as? [String: Any])
        let secondResumption = try XCTUnwrap(secondSetup["sessionResumption"] as? [String: Any])
        XCTAssertEqual(secondResumption["handle"] as? String, "resume-token-999")

        let staleClose = firstSocket.onClosed
        secondSocket.emitJSON(["setupComplete": [:]])
        try await Task.sleep(nanoseconds: 30_000_000)
        staleClose?("late disconnect from prior socket", true)
        XCTAssertTrue(firstSocket.closed)
        XCTAssertTrue(unexpectedDisconnects.isEmpty, "Silent goAway handoff must not drop the active call")

        transport.stop()
        XCTAssertFalse(audioEngine.started)
    }

    private func startLiveCall(store: IOSConversationStore? = nil, model: GeminiLiveModel = .standard) async throws -> (
        VoiceCallSession, ChatViewModel, MockGeminiLiveSocket, MockGeminiLiveAudioEngine, MockGeminiDelegationExecutor
    ) {
        let settings = makeIsolatedSettingsStore()
        try settings.saveGeminiLiveConfiguration(apiKey: "test-key", baseUrl: "https://example.test/gemini")
        var preferences = settings.voiceSettings
        preferences.callEngineMode = .geminiLive
        preferences.geminiLiveModel = model
        settings.voiceSettings = preferences
        let vm = ChatViewModel(settingsStore: SettingsStore(userDefaults: settings.defaults), sharedSettings: settings)
        if let store {
            vm.conversationStore = store
            vm.reloadFromStore()
        }
        let socket = MockGeminiLiveSocket()
        socket.acknowledgeSetupImmediately = true
        let audio = MockGeminiLiveAudioEngine()
        let executor = MockGeminiDelegationExecutor()
        let transport = GeminiLiveVoiceTransport(
            configurationProvider: { settings.resolvedGeminiLiveConfiguration() },
            delegationExecutor: executor, model: model, createInteraction: { _ in "duplex-test" },
            instructions: "Amber", webSocketFactory: { socket }, audioEngine: audio
        )
        let session = VoiceCallSession(
            permissionChecker: GrantedGeminiMicrophone(), transportFactory: { transport }, postCallDigestEnabled: false
        )
        await session.startCall(viewModel: vm, sharedSettings: settings)
        XCTAssertEqual(session.phase, .listening)
        return (session, vm, socket, audio, executor)
    }

    func testDuplexNoTimedFramesOrConsumedAppointmentBeforeExpiry() async throws {
        let (session, vm, socket, _, _) = try await startLiveCall(model: .duplex)
        defer { session.endCall() }
        let id = vm.currentConversationId?.toHexDashString()
        let epoch = try XCTUnwrap(session.toolEpoch(for: id))
        let initial = socket.sentObjects.count
        session.pollProactiveVoice(now: Date().addingTimeInterval(152))
        let reply = await VoiceCallSession.executeSetCompanionTool(
            #"{"enabled":true,"durationMinutes":2,"intervalSeconds":5,"next_in_seconds":10}"#,
            conversationID: id, expectedEpoch: epoch, session: session)
        XCTAssertTrue(reply.contains(#""supportsTimedPrompt":false"#))
        let end = try XCTUnwrap(session.companionEndDate)
        session.pollProactiveVoice(now: end.addingTimeInterval(-30))
        await Task.yield()
        XCTAssertEqual(socket.sentObjects.count, initial)
        let status = VoiceCallSession.executeGetCompanionStatusTool(conversationID: id, expectedEpoch: epoch, session: session)
        XCTAssertNotNil(ChatToolCallParsing.jsonObject(status)?["nextDueAtMs"] as? Int64)
        session.pollProactiveVoice(now: end)
        XCTAssertEqual(socket.sentObjects.count, initial, "到期调度不能注入主动文本或音频")
        for _ in 0..<40 where session.isActive { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertFalse(session.isActive)
        // During the drain, the transport independently keeps its continuous 16 kHz stream alive.
        for frame in socket.sentObjects.dropFirst(initial) {
            XCTAssertNil(frame["clientContent"])
            XCTAssertNil(frame["realtimeInput"])
            switch frame["event_type"] as? String {
            case "input.audio.append":
                XCTAssertEqual(frame["data"] as? String, Data(repeating: 0, count: 6_400).base64EncodedString())
            case "interaction.complete", "interaction.disconnect": break
            default: XCTFail("Duplex 到期不应发送其他帧")
            }
        }
    }

    func testTimedPromptDeclarationsAndBothDashScopeFrames() async throws {
        let declarations = GeminiLiveWireProtocol.declarations(supportsSendToChat: true)
        let companion = try XCTUnwrap(declarations.first { $0["name"] as? String == VoiceCompanionRequest.name })
        let parameters = try XCTUnwrap(companion["parameters"] as? [String: Any])
        let properties = try XCTUnwrap(parameters["properties"] as? [String: [String: Any]])
        for key in ["intervalSeconds", "nextInSeconds", "interval_seconds", "next_in_seconds"] {
            XCTAssertEqual(properties[key]?["type"] as? String, "INTEGER")
        }
        for model in [DashScopeVoiceOptions.defaultModel, DashScopeVoiceOptions.liveModel] {
            let socket = MockGeminiLiveSocket()
            let transport = DashScopeRealtimeVoiceTransport(configurationProvider: { nil },
                delegationExecutor: MockGeminiDelegationExecutor(), options: .init(model: model), instructions: "",
                webSocketFactory: { socket }, audioEngine: MockGeminiLiveAudioEngine())
            XCTAssertTrue(transport.supportsTimedPrompt)
            try await transport.sendText("接着聊", proactive: true, socket: socket)
            XCTAssertEqual(socket.sentObjects.compactMap { $0["type"] as? String },
                model == DashScopeVoiceOptions.liveModel ? ["session.item.create"] : ["conversation.item.create", "response.create"])
        }
    }

    func testDuplexSessionKeepsConcurrentUserCaptionsAndRejectsTextBeforeMutation() async throws {
        let (session, vm, socket, audio, _) = try await startLiveCall(model: .duplex)
        defer { session.endCall() }
        let count = vm.messages.count
        XCTAssertFalse(session.sendCallText("测试"))
        XCTAssertTrue(session.fallbackNotice?.contains("仅支持语音") == true)
        XCTAssertEqual(vm.messages.count, count)
        XCTAssertEqual(audio.flushCount, 0)
        for id in ["a", "b"] {
            socket.emitJSON(["event_type": "output.transcript.start", "source": "user", "transcript_id": id])
            socket.emitJSON(["event_type": "output.transcript.delta", "text": id, "transcript_id": id])
            XCTAssertEqual(session.liveUserTranscript, id)
        }
        socket.emitJSON(["event_type": "output.transcript.delta", "text": "1", "transcript_id": "a"])
        XCTAssertEqual(session.liveUserTranscript, "a1")
        socket.emitJSON(["event_type": "output.transcript.stop", "transcript_id": "a"])
        XCTAssertEqual(session.liveUserTranscript, "b")
        socket.emitJSON(["event_type": "output.transcript.stop", "transcript_id": "b"])
        XCTAssertEqual(vm.messages.filter(ChatMessageProjector.isVoiceCallTranscript).map { $0.toText() }, ["a1", "b"])
    }

    func testDuplexLateAcknowledgementPersistsOnceAfterDelegationFinishes() async throws {
        let (session, vm, socket, _, executor) = try await startLiveCall(model: .duplex)
        executor.holdNextResult = true
        socket.emitJSON(["event_type":"function_call", "call_id":"task", "name":"delegate_to_main_brain",
                         "arguments":["task":"查日程"]])
        try await waitUntil { executor.heldResult != nil }
        socket.emitJSON(["event_type":"output.transcript.start", "transcript_id":"ack", "source":"model"])
        socket.emitJSON(["event_type":"output.transcript.delta", "transcript_id":"ack", "text":"我查一下"])
        try XCTUnwrap(executor.heldResult).resume()
        try await waitUntil { socket.sentObjects.contains { $0["event_type"] as? String == "function_result" } }
        socket.emitJSON(["event_type":"output.transcript.stop", "transcript_id":"ack"])
        session.endCall()
        XCTAssertEqual(vm.messages.filter(ChatMessageProjector.isVoiceCallTranscript).map { $0.toText() }, ["我查一下"])
    }

    func testToolHangupWaitsForQuietQueuedGeminiAudio() async throws {
        let dir = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = IOSConversationStore(baseDirectory: dir)
        await store.bootstrap()
        let (session, vm, socket, audio, _) = try await startLiveCall(store: store)
        defer { session.endCall() }
        let id = try XCTUnwrap(vm.currentConversationId?.toHexDashString())
        let epoch = try XCTUnwrap(session.toolEpoch(for: id))
        socket.emitJSON(["serverContent": ["outputTranscription": ["text": "晚安。", "finished": true]]])
        _ = session.endFromTool(conversationID: id, expectedEpoch: epoch, immediate: false)
        try await Task.sleep(for: .milliseconds(1_150))
        XCTAssertTrue(session.isActive, "Caption completion is not turn completion")
        socket.emitJSON(["serverContent": ["modelTurn": ["parts": [
            ["inlineData": ["mimeType": "audio/pcm;rate=24000", "data": "AQI="]]
        ]]]])
        XCTAssertEqual(audio.enqueuedPCM.count, 1)
        audio.onOutputLevelChanged?(0.002)
        audio.onPlaybackProgress?(0, 120_000)
        socket.emitJSON(["serverContent": ["turnComplete": true]])
        try await Task.sleep(for: .milliseconds(4_100))
        XCTAssertTrue(session.isActive)
        audio.onPlaybackProgress?(120_000, 0)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertTrue(session.isActive)
        for _ in 0..<30 where session.isActive { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertFalse(session.isActive)
    }

    func testInvalidCompanionDurationIsAnErrorInGeminiToolResponse() async throws {
        let (session, _, socket, _, _) = try await startLiveCall()
        defer { session.endCall() }
        socket.emitJSON(["toolCall": ["functionCalls": [[
            "name": VoiceCompanionRequest.name, "id": "invalid-duration",
            "args": ["enabled": true, "durationMinutes": 0]
        ]]]])
        for _ in 0..<50 where socket.responses.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        let reply = try XCTUnwrap(socket.responses.first?["response"] as? [String: Any])
        XCTAssertEqual(reply["status"] as? String, "error")
        XCTAssertTrue((reply["error"] as? String)?.contains("invalid_duration") == true)
        XCTAssertFalse(session.isCompanionModeActive)
    }

    func testCompanionFunctionKeepsControlInThisCallAndPulsesAfterSilence() async throws {
        let (session, vm, socket, audio, executor) = try await startLiveCall()
        defer { session.endCall() }

        // Casual spoken request alone must not force companion mode on before the model calls the tool.
        socket.emitJSON(["serverContent": ["inputTranscription": ["text": "陪我聊 45 分钟吧", "finished": true]]])
        socket.emitJSON(["serverContent": ["outputTranscription": ["text": "好呀，我陪你聊。", "finished": true], "turnComplete": true]])
        XCTAssertFalse(session.isCompanionModeActive)
        XCTAssertNil(session.companionEndDate)

        let call: [String: Any] = [
            "name": VoiceCompanionRequest.name, "id": "companion-1",
            "args": ["enabled": true, "durationMinutes": 45, "contextHint": "外面冷，想听故事"]
        ]
        socket.emitJSON(["toolCall": ["functionCalls": [call, call]]])
        for _ in 0..<50 where socket.responses.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(socket.responses.count, 1)
        XCTAssertNil(socket.responses.first?["scheduling"])
        let reply = try XCTUnwrap(socket.responses.first?["response"] as? [String: Any])
        let result = try XCTUnwrap(reply["result"] as? String)
        XCTAssertTrue(result.contains("45 分钟"))
        XCTAssertTrue(session.isCompanionModeActive)
        XCTAssertEqual(audio.nearFieldMode, .nearFieldGate)
        let endAfterStart = try XCTUnwrap(session.companionEndDate)
        socket.emitJSON(["serverContent": ["inputTranscription": ["text": "   "]]])
        XCTAssertEqual(session.phase, .listening)
        XCTAssertTrue(result.contains("距上次互动"))
        XCTAssertTrue(executor.executedPrompts.isEmpty)
        session.pollProactiveVoice(now: Date().addingTimeInterval(21))
        for _ in 0..<50 where socket.sentObjects.last?["clientContent"] == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        let content = try XCTUnwrap(socket.sentObjects.last?["clientContent"] as? [String: Any])
        let turns = try XCTUnwrap(content["turns"] as? [[String: Any]])
        let text = try XCTUnwrap((turns.first?["parts"] as? [[String: String]])?.first?["text"])
        XCTAssertTrue(text.contains("陪伴还剩约 45 分钟"))
        XCTAssertTrue(text.contains("外面冷，想听故事"))
        XCTAssertFalse(vm.messages.contains { $0.toText().contains("陪伴参考资料") })

        socket.emitJSON(["toolCall": ["functionCalls": [[
            "name": VoiceCompanionRequest.statusToolName, "id": "companion-status-1",
            "args": [:]
        ]]]])
        for _ in 0..<50 where socket.responses.count < 2 { try await Task.sleep(for: .milliseconds(10)) }
        let statusReply = try XCTUnwrap((socket.responses[1]["response"] as? [String: Any])?["result"] as? String)
        XCTAssertTrue(statusReply.contains(#""companion_active":true"#))
        XCTAssertTrue(statusReply.contains(#""remaining_minutes":45"#))

        // Model extends and later exits companion mode cleanly while keeping the call active.
        socket.emitJSON(["toolCall": ["functionCalls": [[
            "name": VoiceCompanionRequest.name, "id": "companion-2",
            "args": ["enabled": true, "durationMinutes": 15]
        ]]]])
        for _ in 0..<50 where socket.responses.count < 3 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(try XCTUnwrap(session.companionEndDate).timeIntervalSince(endAfterStart), 900, accuracy: 2)

        socket.emitJSON(["toolCall": ["functionCalls": [[
            "name": VoiceCompanionRequest.name, "id": "companion-3",
            "args": ["enabled": false]
        ]]]])
        for _ in 0..<50 where socket.responses.count < 4 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(session.isCompanionModeActive)
        XCTAssertNil(session.companionEndDate)
        XCTAssertEqual(audio.nearFieldMode, .off)
        XCTAssertTrue(session.isActive)
    }

    func testRetimingSentCompanionTurnDropsLateAudioAndTranscriptOnly() async throws {
        let (session, vm, socket, audio, _) = try await startLiveCall()
        defer { session.endCall() }
        let id = vm.currentConversationId?.toHexDashString()
        let epoch = try XCTUnwrap(session.toolEpoch(for: id))
        func configure(_ json: String) async {
            _ = await VoiceCallSession.executeSetCompanionTool(json, conversationID: id, expectedEpoch: epoch, session: session)
        }
        func reply(_ text: String) {
            socket.emitJSON(["serverContent": [
                "modelTurn": ["parts": [["inlineData": ["mimeType": "audio/pcm;rate=24000", "data": "AQI="]]]],
                "outputTranscription": ["text": text, "finished": true], "turnComplete": true
            ]])
        }
        for change in [#"{"enabled":true,"intervalSeconds":0}"#, #"{"enabled":false}"#, #"{"enabled":true,"intervalSeconds":60}"#] {
            await configure(#"{"enabled":true,"intervalSeconds":10}"#)
            let sent = socket.sentObjects.count
            let played = audio.enqueuedPCM.count
            session.pollProactiveVoice(now: Date().addingTimeInterval(11))
            try await waitUntil { socket.sentObjects.dropFirst(sent).contains { $0["clientContent"] != nil } }
            if change == #"{"enabled":false}"# {
                // A completed transcript is not the PCM turn boundary.
                socket.emitJSON(["serverContent": ["outputTranscription": ["text": "已说的前半句", "finished": true]]])
            }
            await configure(change)
            reply("迟到的主动接话")
            XCTAssertEqual(audio.enqueuedPCM.count, played)
            XCTAssertFalse(vm.messages.contains { $0.toText().contains("迟到的主动接话") })
            socket.emitJSON(["serverContent": ["inputTranscription": ["text": "在吗", "finished": true]]])
            await configure(#"{"enabled":true,"intervalSeconds":0}"#)
            reply("在的")
            XCTAssertEqual(audio.enqueuedPCM.count, played + 1)
            XCTAssertEqual(vm.messages.filter { $0.toText() == "在的" }.count, played + 1)
        }
        XCTAssertEqual(vm.messages.filter { $0.toText() == "已说的前半句" }.count, 1)
        session.work.enqueue("委派已完成")
        session.pollProactiveVoice()
        try await waitUntil { session.work.results.isEmpty }
        await configure(#"{"enabled":false}"#)
        reply("委派结果")
        XCTAssertEqual(audio.enqueuedPCM.count, 4)
        XCTAssertTrue(vm.messages.contains { $0.toText() == "委派结果" })
    }

    func testPauseBeforeFirstReadingFrameSilencesOnlyOldTurn() async throws {
        let (session, vm, socket, audio, _) = try await startLiveCall()
        defer { session.endCall() }
        let initial = socket.sentObjects.count
        XCTAssertTrue(session.sendCallText("朗读：" + String(repeating: "月色如水。", count: 50)))
        for _ in 0..<100 where socket.sentObjects.count == initial { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(session.reading.state, .reading)
        session.pauseReadingManually()
        let frame: [String: Any] = ["serverContent": [
            "modelTurn": ["parts": [["inlineData": ["mimeType": "audio/pcm;rate=24000", "data": "AQI="]]]]
        ]]
        socket.emitJSON(frame)
        XCTAssertTrue(audio.enqueuedPCM.isEmpty)
        socket.emitJSON(["serverContent": ["turnComplete": true]])
        XCTAssertEqual(session.reading.state, .pausedManually)
        session.resumeReadingPlayback()
        await Task.yield()
        socket.emitJSON(frame)
        XCTAssertEqual(audio.enqueuedPCM, [Data([1, 2])])
        XCTAssertFalse(vm.messages.isEmpty)
    }

    func testManualInterruptSilencesOnlyCurrentGeminiTurnAndPreservesDelegation() async throws {
        let (session, vm, socket, audio, executor) = try await startLiveCall()
        defer { session.endCall() }
        let pcm = Data([1, 2])
        let frame: [String: Any] = ["serverContent": [
            "modelTurn": ["parts": [["inlineData": ["mimeType": "audio/pcm;rate=24000", "data": pcm.base64EncodedString()]]]],
            "outputTranscription": ["text": "正在说"]
        ]]
        for delegated in [false, true] {
            if delegated {
                executor.holdNextResult = true
                socket.delegate(["call"])
                for _ in 0..<50 where executor.heldResult == nil { try await Task.sleep(for: .milliseconds(5)) }
                XCTAssertNotNil(executor.heldResult)
            }
            let count = audio.enqueuedPCM.count
            socket.emitJSON(frame)
            XCTAssertEqual(audio.enqueuedPCM.count, count + 1)
            session.interruptAndListen()
            socket.emitJSON(frame)
            XCTAssertEqual(audio.flushCount, count + 1)
            XCTAssertEqual(audio.enqueuedPCM.count, count + 1)
            XCTAssertEqual(session.liveAgentCaption, "")
            XCTAssertNotEqual(session.phase, .speaking)
            socket.emitJSON(["serverContent": ["turnComplete": true]])
            XCTAssertEqual(session.phase, delegated ? .acting : .listening)
        }
        XCTAssertEqual(executor.cancelCount, 0)
        try XCTUnwrap(executor.heldResult).resume()
        for _ in 0..<50 where socket.responses.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(socket.responses.count, 1)
        socket.emitJSON(frame)
        XCTAssertEqual(audio.enqueuedPCM, [pcm, pcm, pcm])
        XCTAssertEqual(session.phase, .speaking)
        XCTAssertEqual(vm.messages.filter { $0.toText() == "正在说" }.count, 2)
    }

    func testGeminiDelegationKeepsFirstAndRepliesBusyOnceToSecond() async throws {
        let (session, _, socket, _, executor) = try await startLiveCall()
        defer { session.endCall() }
        executor.holdNextResult = true
        socket.delegate(["first", "second", "second"])
        for _ in 0..<50 where executor.heldResult == nil || socket.responses.isEmpty {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(executor.executedPrompts, ["first"])
        XCTAssertEqual(executor.cancelCount, 0)
        XCTAssertEqual(session.phase, .acting)
        let second = try XCTUnwrap(socket.responses.first)
        XCTAssertEqual(second["id"] as? String, "second")
        let body = try XCTUnwrap(second["response"] as? [String: String])
        XCTAssertEqual(body["status"], "error")
        XCTAssertTrue(body["result"]?.contains("未执行") == true)
        try XCTUnwrap(executor.heldResult).resume()
        for _ in 0..<50 where socket.responses.count < 2 { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(socket.responses.compactMap { $0["id"] as? String }, ["second", "first"])
        XCTAssertEqual(session.phase, .listening)
    }

    func testServerCancellationEndsOnlyMatchingDelegationAndCaptionsPersistOnce() async throws {
        let (session, vm, socket, _, executor) = try await startLiveCall()
        executor.holdNextResult = true
        socket.delegate(["active"])
        for _ in 0..<50 where executor.heldResult == nil { try await Task.sleep(for: .milliseconds(5)) }
        socket.emitJSON(["toolCallCancellation": ["ids": ["other"]]])
        XCTAssertEqual(session.phase, .acting)
        socket.emitJSON(["serverContent": ["outputTranscription": ["text": "我查一下"]]])
        for _ in 0..<2 { socket.emitJSON(["toolCallCancellation": ["ids": ["active"]]]) }
        XCTAssertEqual(executor.cancelCount, 1)
        XCTAssertEqual(session.phase, .listening)
        XCTAssertNil(session.activeStatusLine)
        socket.emitJSON(["serverContent": ["turnComplete": true]])
        socket.emitJSON(["serverContent": ["outputTranscription": ["text": "你好"]]])
        XCTAssertEqual(session.phase, .speaking)
        XCTAssertEqual(session.liveAgentCaption, "你好")
        socket.emitJSON(["serverContent": ["outputTranscription": ["text": "朋友", "finished": true], "turnComplete": true]])
        XCTAssertEqual(session.phase, .listening)
        socket.emitJSON(["serverContent": ["outputTranscription": ["text": "下次见"]]])
        XCTAssertEqual(session.liveAgentCaption, "下次见")
        session.endCall()
        XCTAssertEqual(vm.messages.filter(ChatMessageProjector.isVoiceCallTranscript).map { $0.toText() }, ["我查一下", "你好朋友", "下次见"])
        XCTAssertTrue(socket.responses.isEmpty)
    }

    // MARK: - 3. Settings Persistence & Gemini Provider Config Reuse

    func testFullDuplexIgnoresSavedPushToTalkAndKeepsRealMicrophoneMute() async throws {
        let settings = makeIsolatedSettingsStore()
        try settings.saveGeminiLiveConfiguration(apiKey: "test-key", baseUrl: "https://example.test/gemini")
        var prefs = settings.voiceSettings
        prefs.callEngineMode = .geminiLive
        prefs.callInterruptMode = .pushToTalk
        settings.voiceSettings = prefs
        let vm = ChatViewModel(settingsStore: SettingsStore(userDefaults: settings.defaults), sharedSettings: settings)
        let socket = MockGeminiLiveSocket()
        socket.acknowledgeSetupImmediately = true
        let audioEngine = MockGeminiLiveAudioEngine()
        let transport = GeminiLiveVoiceTransport(
            configurationProvider: { settings.resolvedGeminiLiveConfiguration() },
            delegationExecutor: MockGeminiDelegationExecutor(),
            instructions: "你是 Amber",
            webSocketFactory: { socket },
            audioEngine: audioEngine
        )
        let session = VoiceCallSession(
            permissionChecker: GrantedGeminiMicrophone(),
            transportFactory: { transport },
            postCallDigestEnabled: false
        )
        await session.startCall(viewModel: vm, sharedSettings: settings)
        defer { session.endCall() }
        XCTAssertTrue(session.isRealtimeFullDuplex)
        XCTAssertEqual(session.interruptMode, .auto)
        session.toggleMute()
        session.updateInterruptMode(.pushToTalk)
        session.beginPushToTalk()
        XCTAssertEqual(session.interruptMode, .auto)
        XCTAssertEqual(settings.voiceSettings.callInterruptMode, .pushToTalk)
        XCTAssertFalse(session.isPushToTalkActive)
        XCTAssertTrue(session.isMuted)
        XCTAssertTrue(audioEngine.muted)
        XCTAssertEqual(session.phase, .listening)

        let previousCount = socket.sentObjects.count
        audioEngine.onMicPCM16kChunk?(Data([1, 2]), 0.2)
        session.toggleMute()
        let unmuted = Data([3, 4])
        audioEngine.onMicPCM16kChunk?(unmuted, 0.2)
        for _ in 0..<50 where socket.sentObjects.count == previousCount {
            try await Task.sleep(for: .milliseconds(5))
        }
        let frames = socket.sentObjects.compactMap { message -> String? in
            let input = message["realtimeInput"] as? [String: Any]
            let audio = input?["audio"] as? [String: Any]
            return audio?["data"] as? String
        }
        XCTAssertEqual(frames, [unmuted.base64EncodedString()])
    }

    func testMissingGeminiKeyFailsAtCallEntryWithConfigurationAction() async {
        let settings = makeIsolatedSettingsStore()
        var preferences = settings.voiceSettings
        preferences.callEngineMode = .geminiLive
        settings.voiceSettings = preferences
        let viewModel = ChatViewModel(
            settingsStore: SettingsStore(userDefaults: settings.defaults), sharedSettings: settings
        )
        let session = VoiceCallSession(permissionChecker: SkipPermissionPromptChecker(), postCallDigestEnabled: false)

        await session.startCall(viewModel: viewModel, sharedSettings: settings)

        XCTAssertEqual(session.phase, .failed)
        XCTAssertTrue(session.requiresGeminiConfiguration)
        XCTAssertTrue(session.errorMessage?.contains("API Key") == true)
        session.dismissFailedState()
        XCTAssertFalse(session.requiresGeminiConfiguration)
    }

    func testVoiceSettingsPersistGeminiLiveAndReuseConfiguredGeminiProvider() throws {
        let store = makeIsolatedSettingsStore()

        var prefs = store.voiceSettings
        prefs.callEngineMode = .geminiLive
        prefs.geminiLiveVoice = .zephyr
        prefs.geminiLiveModel = .extendedThinking
        store.voiceSettings = prefs

        let reloaded = store.voiceSettings
        XCTAssertEqual(reloaded.callEngineMode, .geminiLive)
        XCTAssertTrue(reloaded.callEngineMode.isRealtime)
        XCTAssertEqual(reloaded.geminiLiveVoice, .zephyr)
        XCTAssertEqual(reloaded.geminiLiveModel, .extendedThinking)

        // Add a Google API-Key provider with custom proxy Base URL and verify resolution.
        let googleProvider = ProviderSetting.Google(
            id: KotlinUuid.companion.random(),
            enabled: true,
            name: "My Gemini Proxy",
            models: [],
            balanceOption: BalanceOption(enabled: false, apiPath: "", resultPath: ""),
            builtIn: false,
            descriptionText: nil,
            shortDescriptionText: nil,
            apiKey: "AIza-custom-proxy-key",
            baseUrl: "https://proxy.myhost.dev/gemini/v1beta",
            vertexAI: false,
            useServiceAccount: false,
            privateKey: "",
            serviceAccountEmail: "",
            location: "us-central1",
            projectId: "",
            authMode: GoogleAuthMode.apiKey
        )
        _ = store.addProvider(googleProvider)

        let resolved = try XCTUnwrap(store.resolvedGeminiLiveConfiguration())
        XCTAssertEqual(resolved.providerName, "My Gemini Proxy")
        XCTAssertEqual(resolved.apiKey, "AIza-custom-proxy-key")
        XCTAssertEqual(resolved.baseUrl, "https://proxy.myhost.dev/gemini/v1beta")
        XCTAssertEqual(resolved.hostLabel, "proxy.myhost.dev")

        XCTAssertThrowsError(try store.saveGeminiLiveConfiguration(apiKey: "new-key", baseUrl: "invalid"))
        XCTAssertThrowsError(try store.saveGeminiLiveConfiguration(apiKey: "", baseUrl: "https://voice.example.test"))
        try store.saveGeminiLiveConfiguration(apiKey: " new-key ", baseUrl: "https://voice.example.test")
        try store.saveGeminiLiveConfiguration(apiKey: "", baseUrl: "https://voice.example.test")
        let voice = try XCTUnwrap(store.resolvedGeminiLiveConfiguration())
        XCTAssertEqual(voice.apiKey, "new-key")
        XCTAssertEqual(voice.baseUrl, "https://voice.example.test")
        XCTAssertEqual((store.snapshot.providers.first { $0.name == googleProvider.name } as? ProviderSetting.Google)?.apiKey,
                       "AIza-custom-proxy-key")
        XCTAssertNotNil(store.loadVoiceCredential(key: IOSCredentialSideTable.geminiLiveCredentials))
        XCTAssertFalse(store.defaults.dictionaryRepresentation().values.contains { value in
            (value as? String)?.contains("new-key") == true
                || (value as? Data).flatMap { String(data: $0, encoding: .utf8) }?.contains("new-key") == true
        })
    }

    func testGeminiLiveExecutesSendToChatToolAndReturnsVisibleToolResponse() async throws {
        var createdSockets: [MockGeminiLiveSocket] = []
        let audioEngine = MockGeminiLiveAudioEngine()
        let delegationExecutor = MockGeminiDelegationExecutor()
        let settings = makeIsolatedSettingsStore()
        try settings.saveGeminiLiveConfiguration(apiKey: "test-key", baseUrl: "https://example.test/gemini")

        let transport = GeminiLiveVoiceTransport(
            configurationProvider: { settings.resolvedGeminiLiveConfiguration() },
            delegationExecutor: delegationExecutor,
            voice: .kore,
            model: .standard,
            instructions: "测试提示词",
            initialItems: [],
            webSocketFactory: {
                let s = MockGeminiLiveSocket()
                s.acknowledgeSetupImmediately = true
                createdSockets.append(s)
                return s
            },
            audioEngine: audioEngine
        )
        var receivedRequests: [VoiceSendToChatRequest] = []
        transport.attach(callbacks: VoiceCallTransportCallbacks(
            onAssistantTextDelta: { _ in },
            onAssistantTurnCompleted: {},
            onAssistantTurnFailed: { _ in },
            onStatusChanged: { _, _ in },
            sendToChat: { request in
                receivedRequests.append(request)
                return VoiceCallTool.result("sent_to_chat", fields: ["visible": true, "message_id": "msg-42"])
            }
        ))

        try await transport.start()
        defer { transport.stop() }
        let socket = try XCTUnwrap(createdSockets.first)

        // Valid send_to_chat call
        socket.emitJSON([
            "toolCall": [
                "functionCalls": [
                    [
                        "id": "call-send-1",
                        "name": VoiceSendToChatRequest.name,
                        "args": [
                            "title": "查到的链接",
                            "content": "[Amber](https://amber.example.com)"
                        ]
                    ],
                    [
                        "id": "call-send-empty",
                        "name": VoiceSendToChatRequest.name,
                        "args": [
                            "content": "   "
                        ]
                    ]
                ]
            ]
        ])

        try await waitUntil { socket.responses.count == 2 }
        XCTAssertEqual(receivedRequests, [
            VoiceSendToChatRequest(content: "[Amber](https://amber.example.com)", title: "查到的链接")
        ])
        XCTAssertTrue(delegationExecutor.executedPrompts.isEmpty)

        let okResponse = try XCTUnwrap(socket.responses.first { $0["id"] as? String == "call-send-1" })
        XCTAssertEqual(okResponse["name"] as? String, VoiceSendToChatRequest.name)
        XCTAssertNil(okResponse["scheduling"])
        let okPayload = try XCTUnwrap(okResponse["response"] as? [String: Any])
        XCTAssertEqual(okPayload["status"] as? String, "completed")
        XCTAssertTrue((okPayload["result"] as? String)?.contains("sent_to_chat") == true)

        let invalidResponse = try XCTUnwrap(socket.responses.first { $0["id"] as? String == "call-send-empty" })
        let invalidPayload = try XCTUnwrap(invalidResponse["response"] as? [String: Any])
        XCTAssertEqual(invalidPayload["status"] as? String, "error")
        XCTAssertTrue((invalidPayload["result"] as? String)?.contains("invalid_send_to_chat_request") == true)
    }

    func testLive1MigratesLegacyChoicesAndWaitsForThinkingIdle() throws {
        for (old, model) in [("gemini-3.8-live", GeminiLiveModel.standard),
                             ("gemini-3.8-live-extended-thinking", .extendedThinking)] {
            let data = try JSONSerialization.data(withJSONObject: [
                "geminiLiveModel": old, "geminiLiveVoice": "Puck", "callEngineMode": "gemini_live"
            ])
            let settings = try JSONDecoder().decode(IOSVoiceSettings.self, from: data)
            XCTAssertEqual(settings.geminiLiveVoice, .puck)
            XCTAssertEqual(settings.geminiLiveModel, model)
            XCTAssertEqual(settings.callEngineMode, .geminiLive)
            let frame = GeminiLiveWireProtocol.buildSetupMessage(model: model.rawValue, instructions: "Amber",
                                                                 customVoice: "voice_custom")
            let setup = try XCTUnwrap(frame["setup"] as? [String: Any])
            XCTAssertEqual(setup["model"] as? String, "models/gemini-live-1")
            let generation = try XCTUnwrap(setup["generationConfig"] as? [String: Any])
            XCTAssertEqual(generation["thinkingConfig"] as? [String: String],
                           ["thinkingLevel": model == .standard ? "MINIMAL" : "MEDIUM"])
            let json = String(decoding: try JSONSerialization.data(withJSONObject: setup), as: UTF8.self)
            let speech = try XCTUnwrap(generation["speechConfig"] as? [String: Any])
            XCTAssertEqual(speech["voiceConfig"] as? [String: String], ["voice": "voice_custom"])
            for key in ["thinkingBudget", "thinking_budget", "XHIGH", "enable_affective_dialog", "proactive_audio", "historyConfig"] {
                XCTAssertFalse(json.contains(key))
            }
            if model == .extendedThinking {
                let tools = try XCTUnwrap(setup["tools"] as? [[String: Any]])
                let functions = try XCTUnwrap(tools.first?["functionDeclarations"] as? [[String: Any]])
                XCTAssertEqual(functions.count, 4)
                XCTAssertTrue(functions.allSatisfy { $0["behavior"] as? String == "NON_BLOCKING" })
            }
        }
        XCTAssertEqual(IOSVoiceSettings().geminiLiveVoice, .fola)
        let partial = Data(#"{"serverContent":{"turnComplete":true,"interactionStatus":"IN_PROGRESS","modelTurn":{"parts":[{"inlineData":{"mimeType":"audio/pcm","data":"AAAAAA=="}}]}}}"#.utf8)
        XCTAssertEqual(GeminiLiveWireProtocol.parseServerMessage(partial, model: .extendedThinking), [])
        XCTAssertEqual(GeminiLiveWireProtocol.parseServerMessage(partial), [.turnComplete])
        let idle = Data(#"{"serverContent":{"interactionStatus":"IDLE"}}"#.utf8)
        XCTAssertEqual(GeminiLiveWireProtocol.parseServerMessage(idle, model: .extendedThinking), [.turnComplete])
    }

    func testBailianDecisionInheritsOnlyOfficialVoiceWorkspace() throws {
        let store = makeIsolatedSettingsStore()
        var settings = store.jevSettings
        settings.setAPIStyle(.bailianSystemone)
        store.updateJevSettings(settings)
        try store.saveDashScopeRealtime(apiKey: "fixture", baseUrl: "wss://proxy.example/live")
        XCTAssertNil(store.jevSettings.resolvedEndpoint)
        try store.saveDashScopeRealtime(apiKey: "fixture", baseUrl: "wss://ws.custom.maas.aliyuncs.com/api-ws/v1/live")
        XCTAssertEqual(store.jevSettings.resolvedEndpoint?.host, "ws.custom.maas.aliyuncs.com")
        var voice = store.voiceSettings
        voice.dashScopeVoice.workspaceID = " ws-123 "
        voice.dashScopeVoice.region = .singapore
        store.voiceSettings = voice
        let runtime = IOSSharedSettingsStore.loadPersistedJevSettings(defaults: store.defaults)
        XCTAssertEqual(runtime.resolvedEndpoint?.host, "ws-123.ap-southeast-1.maas.aliyuncs.com")
        XCTAssertEqual(runtime.resolvedEndpoint, store.jevSettings.resolvedEndpoint)
        XCTAssertNil(runtime.customEndpoint)
        settings = store.jevSettings
        XCTAssertTrue(settings.setEndpoint("relay.example/decision"))
        store.updateJevSettings(settings)
        voice.dashScopeVoice.region = .beijing
        store.voiceSettings = voice
        XCTAssertEqual(store.jevSettings.resolvedEndpoint?.host, "relay.example")
        XCTAssertEqual(store.jevSettings.defaultEndpoint?.host, "ws-123.cn-beijing.maas.aliyuncs.com")
        XCTAssertEqual(store.resolvedDashScopeRealtime()?.baseUrl, "wss://ws.custom.maas.aliyuncs.com")
    }

    func testDashScopeEndpointCredentialIsolationAndFallback() throws {
        let store = makeIsolatedSettingsStore()
        let address = "https://ws123.cn-beijing.maas.aliyuncs.com/compatible-mode/v1"
        _ = store.addProvider(IosSettingsMutations.shared.buildOpenAIProvider(
            name: "百炼", apiKey: "catalog-fixture", baseUrl: address, modelName: "Test", modelId: "qwen"))
        XCTAssertEqual(store.resolvedDashScopeRealtime()?.apiKey, "catalog-fixture")
        XCTAssertFalse(DashScopeRealtimeWire.officialBase("https://dashscope.aliyuncs.com.example.org"))
        XCTAssertFalse(DashScopeRealtimeWire.officialBase("https://dashscope.aliyuncs.com@relay.invalid"))
        let url = try XCTUnwrap(DashScopeRealtimeWire.socketURL(base: address, model: "test & beta"))
        XCTAssertEqual(url.scheme, "wss")
        XCTAssertEqual(url.host, "ws123.cn-beijing.maas.aliyuncs.com")
        XCTAssertEqual(url.path, "/api-ws/v1/realtime")
        XCTAssertEqual(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
                       [URLQueryItem(name: "model", value: "test & beta")])
        try store.saveDashScopeRealtime(apiKey: "dedicated-fixture", baseUrl: "wss://dashscope-intl.aliyuncs.com/api-ws/v1/realtime?key=stale")
        XCTAssertEqual(store.resolvedDashScopeRealtime()?.apiKey, "dedicated-fixture")
        XCTAssertEqual(store.resolvedDashScopeRealtime()?.baseUrl, "wss://dashscope-intl.aliyuncs.com")
        try store.saveGeminiLiveCustomVoice("voicekey_private")
        XCTAssertEqual(store.geminiLiveCustomVoice, "voicekey_private")
        let persisted = try PropertyListSerialization.data(fromPropertyList: store.defaults.dictionaryRepresentation(), format: .binary, options: 0)
        XCTAssertNil(persisted.range(of: Data("voicekey_private".utf8)))
        try store.saveGeminiLiveCustomVoice("")
        XCTAssertEqual(store.geminiLiveCustomVoice, "")
        XCTAssertNil(persisted.range(of: Data("dedicated-fixture".utf8)))
        try store.saveDashScopeRealtime(apiKey: "", baseUrl: "")
        XCTAssertEqual(store.resolvedDashScopeRealtime()?.apiKey, "catalog-fixture")
    }

    func testBailianModelsMigrateVoiceAndResolveWorkspace() throws {
        var options = try JSONDecoder().decode(DashScopeVoiceOptions.self, from: Data(
            #"{"model":"qwen-audio-3.1-realtime-flash","voice":"Tina","vad":"semantic_vad"}"#.utf8))
        XCTAssertEqual(options.voice, "longanqian_v3.1")
        let future = try JSONDecoder().decode(IOSVoiceSettings.self, from: Data(
            #"{"systemSpeechSpeed":1.25,"dashScopeVoice":{"vad":"future","region":"unknown","workspaceID":"ws-42"}}"#.utf8))
        XCTAssertEqual(future.systemSpeechSpeed, 1.25)
        XCTAssertEqual(future.dashScopeVoice.model, DashScopeVoiceOptions.defaultModel)
        XCTAssertEqual(future.dashScopeVoice.vad, .semantic)
        XCTAssertEqual(future.dashScopeVoice.workspaceID, "ws-42")
        XCTAssertNil(future.dashScopeVoice.region)
        XCTAssertEqual(options.effectiveVoice, "longanqian_v3.1")
        XCTAssertFalse(options.voices.contains("Tina"))
        XCTAssertEqual(options.detection, "smart_turn_v2")
        options.model = "qwen3.8-omni-flash-realtime"
        XCTAssertEqual(options.voice, "Tina")
        XCTAssertEqual(options.detection, "semantic_vad")
        XCTAssertNotNil(DashScopeRealtimeWire.socketURL(base: "", options: options))
        options.model = "qwen-audio-4-live"
        XCTAssertEqual(options.voice, "yunshu")
        XCTAssertNil(DashScopeRealtimeWire.socketURL(base: "", options: options))
        options.workspaceID = "ws-123"
        XCTAssertEqual(DashScopeRealtimeWire.socketURL(base: "", options: options)?.absoluteString,
                       "wss://ws-123.cn-beijing.maas.aliyuncs.com/api-ws/v1/live?model=qwen-audio-3.1-live")
        options.region = .singapore
        XCTAssertEqual(DashScopeRealtimeWire.socketURL(base: "", options: options)?.host, "ws-123.ap-southeast-1.maas.aliyuncs.com")
        options.workspaceID = "evil/path"
        XCTAssertNil(DashScopeRealtimeWire.socketURL(base: "", options: options))
        XCTAssertEqual(DashScopeRealtimeWire.socketURL(base: "wss://proxy.example/api-ws/v1/live", options: options)?.host, "proxy.example")
        options.voice = "clone-123"
        options.model = DashScopeVoiceOptions.defaultModel
        XCTAssertEqual(options.voice, "clone-123")
        XCTAssertEqual(DashScopeRealtimeWire.socketURL(base: "", options: options)?.path, "/api-ws/v1/realtime")
    }

    func testLiveWorkspaceRequiredBeforeMicrophone() async throws {
        let settings = makeIsolatedSettingsStore()
        try settings.saveDashScopeRealtime(apiKey: "test", baseUrl: "")
        var prefs = settings.voiceSettings
        prefs.callEngineMode = .dashscopeRealtime
        prefs.dashScopeVoice.model = DashScopeVoiceOptions.liveModel
        settings.voiceSettings = prefs
        let session = VoiceCallSession(permissionChecker: SkipPermissionPromptChecker(), postCallDigestEnabled: false)
        let vm = ChatViewModel(settingsStore: SettingsStore(userDefaults: settings.defaults), sharedSettings: settings)
        await session.startCall(viewModel: vm, sharedSettings: settings)
        XCTAssertEqual(session.phase, .failed)
        XCTAssertTrue(session.errorMessage?.contains("工作空间") == true)
    }

    func testLiveDelegationContinuesWhilePlaybackIsFull() async throws {
        let socket = MockGeminiLiveSocket()
        let audio = MockGeminiLiveAudioEngine()
        let executor = MockGeminiDelegationExecutor()
        executor.holdNextResult = true
        executor.progress = "正在查本周日程"
        var options = DashScopeVoiceOptions()
        options.model = DashScopeVoiceOptions.liveModel
        options.workspaceID = "ws-1"
        let transport = DashScopeRealtimeVoiceTransport(configurationProvider: {
            .init(providerId: "test", providerName: "test", apiKey: "token", baseUrl: "https://dashscope.aliyuncs.com")
        }, delegationExecutor: executor, options: options, instructions: "Amber", webSocketFactory: { socket }, audioEngine: audio)
        defer { transport.stop() }
        var transcripts: [String] = []
        transport.attach(callbacks: .init(onAssistantTextDelta: { _ in }, onAssistantTurnCompleted: {},
            onAssistantTurnFailed: { _ in }, onStatusChanged: { _, _ in },
            onUserTurnCompleted: { _, text in transcripts.append(text) },
            onAssistantTranscriptCompleted: { text, _ in transcripts.append(text) }))
        let start = Task { try await transport.start() }
        try await waitUntil { !socket.sentObjects.isEmpty }
        XCTAssertEqual(socket.connectedHeaders["Authorization"], "Bearer token")
        XCTAssertEqual(socket.connectedURL?.host, "ws-1.cn-beijing.maas.aliyuncs.com")
        let update = try XCTUnwrap(socket.sentObjects.first)
        XCTAssertEqual(update["type"] as? String, "session.update")
        XCTAssertNotNil(update["event_id"])
        let config = try XCTUnwrap(update["session"] as? [String: Any])
        XCTAssertEqual(config["model"] as? String, "qwen-audio-4.0-realtime-preview")
        XCTAssertEqual(config["voice"] as? String, "yunshu")
        XCTAssertEqual(config["delegation"] as? [String: String], ["type":"client"])
        XCTAssertEqual(config["turn_detection"] as? [String: String], ["type":"duplex"])
        XCTAssertNil(config["transport"])
        let tools = try XCTUnwrap(config["tools"] as? [[String: Any]])
        XCTAssertTrue(tools.contains { $0["name"] as? String == VoiceCompanionRequest.statusToolName })
        XCTAssertFalse(audio.started)
        socket.emitJSON(["type": "session.created"])
        socket.emitJSON(["type": "session.updated"])
        try await start.value
        let pcm = Data(repeating: 1, count: 16_000)
        audio.onMicPCM16kChunk?(Data(pcm.prefix(640)), 1)
        try await waitUntil { socket.sentObjects.contains { $0["type"] as? String == "session.input_audio.append" } }
        socket.emitJSON(["type":"session.output_audio.delta", "delta":pcm.base64EncodedString()])
        XCTAssertEqual(audio.enqueuedPCM.reduce(0) { $0 + $1.count }, 12_000)
        socket.emitJSON(["type":"session.input_transcript.delta", "delta":"本周日程"])
        socket.emitJSON(["type":"session.delegation.created", "delegation_id":"d1", "summary":"查询日程"])
        try await waitUntil { socket.sentObjects.contains { $0["type"] as? String == "session.thinking.append" } }
        XCTAssertEqual(transcripts, ["本周日程"])
        XCTAssertEqual(executor.executedPrompts, ["查询日程"])
        XCTAssertTrue(transport.hasActiveDelegation)
        socket.emitJSON(["type":"session.event", "event":["type":"response.output_item.added",
            "item":["type":"function_call", "name":VoiceCompanionRequest.statusToolName,
                    "call_id":"f1", "arguments":"{}", "status":"completed"]]])
        try await waitUntil { socket.sentObjects.contains { ($0["item"] as? [String: Any])?["call_id"] as? String == "f1" } }
        socket.emitJSON(["type":"session.output_transcript.delta", "delta":"我在查"])
        audio.onPlaybackProgress?(6_000, 0)
        XCTAssertEqual(audio.enqueuedPCM.reduce(0) { $0 + $1.count }, 16_000)
        try await waitUntil { transcripts.contains("我在查") }
        executor.heldResult?.resume()
        try await waitUntil { socket.sentObjects.contains { $0["type"] as? String == "session.commentary.append" } }
        let progress = socket.sentObjects.filter { $0["delegation_id"] as? String == "d1" }
        XCTAssertEqual(progress.compactMap { $0["content"] as? String }, ["正在查本周日程", "ok"])
        XCTAssertFalse(socket.sentObjects.contains { $0["type"] as? String == "response.create" })
        transport.interruptPlayback()
        socket.emitJSON(["type":"session.output_audio.delta", "delta":"AQI="])
        XCTAssertEqual(audio.enqueuedPCM.last, Data([1,2]))
        transport.stop()
        try await waitUntil { socket.sentObjects.last?["type"] as? String == "session.close" }
        socket.emitJSON(["type":"session.closed"])
        try await waitUntil { socket.closed }
    }

    func testLiveToolCompletionAndCancellationKeepCaptionOwnership() async throws {
        let socket = MockGeminiLiveSocket()
        let audio = MockGeminiLiveAudioEngine()
        let executor = MockGeminiDelegationExecutor()
        let transport = DashScopeRealtimeVoiceTransport(configurationProvider: {
            .init(providerId: "test", providerName: "test", apiKey: "token", baseUrl: "")
        }, delegationExecutor: executor, options: .init(model: DashScopeVoiceOptions.liveModel, workspaceID: "ws-1"),
        instructions: "Amber", webSocketFactory: { socket }, audioEngine: audio)
        defer { transport.stop() }
        var acknowledgements: [Bool] = []
        var calls = 0
        var pending = 0
        transport.attach(callbacks: .init(onAssistantTextDelta: { _ in }, onAssistantTurnCompleted: {},
            onAssistantTurnFailed: { _ in }, onStatusChanged: { _, _ in },
            onAssistantTranscriptCompleted: { _, ack in acknowledgements.append(ack) },
            onPlaybackProgress: { _, samples in pending = samples },
            getCompanionStatus: { calls += 1; return #"{"ok":true}"# }))
        let start = Task { try await transport.start() }
        try await waitUntil { !socket.sentObjects.isEmpty }
        socket.emitJSON(["type": "session.updated"])
        try await start.value

        let name = VoiceCompanionRequest.statusToolName
        var item = ["type":"function_call", "name":name, "call_id":"f1", "arguments":""]
        socket.emitJSON(["type":"session.event", "event":["type":"response.output_item.added", "item":item]])
        XCTAssertEqual(calls, 0)
        item["arguments"] = "{}"
        socket.emitJSON(["type":"session.event", "event":["type":"response.output_item.done", "item":item]])
        XCTAssertEqual(calls, 1)
        for id in ["f1", "f2"] {
            socket.emitJSON(["type":"session.event", "event":["type":"response.function_call_arguments.done",
                            "call_id":id, "name":name, "arguments":"{}"]])
        }
        XCTAssertEqual(calls, 2)

        let request = ["type":"session.delegation.created", "delegation_id":"d", "summary":"查日程"]
        transport.consume([.caption(id: "before", user: false, delta: "好", final: nil)], from: socket)
        executor.holdNextResult = true
        socket.emitJSON(request)
        try await waitUntil { executor.heldResult != nil }
        socket.emitJSON(["type":"session.output_transcript.delta", "delta":"我查查"])
        transport.cancelCurrentTurn()
        try await waitUntil { socket.sentObjects.contains { $0["type"] as? String == "session.commentary.append" } }
        socket.emitJSON(request)
        XCTAssertNil(transport.progressFrame(id: "d", status: "late"))
        XCTAssertEqual(executor.cancelCount, 1)
        XCTAssertFalse(transport.hasActiveDelegation)
        transport.consume([.caption(id: "before", user: false, delta: "", final: "好"),
                           .caption(id: "after", user: false, delta: "", final: "到了")], from: socket)
        try await waitUntil { acknowledgements.count == 3 }
        XCTAssertEqual(acknowledgements, [true, false, true])
        let replies = socket.sentObjects.filter { $0["delegation_id"] as? String == "d" }
        XCTAssertEqual(replies.count, 1)
        XCTAssertNotNil(replies.first?["error"] as? [String: Any])
        XCTAssertEqual(executor.executedPrompts, ["查日程"])

        transport.consume([.audioChunk(Data(repeating: 1, count: 12_004)),
                           .audioChunk(Data(repeating: 2, count: 480_000))], from: socket)
        audio.onPlaybackProgress?(0, 6_000)
        XCTAssertEqual(pending, 246_000)
        let head = audio.enqueuedPCM.count
        audio.onPlaybackProgress?(6_000, 0)
        XCTAssertEqual(audio.enqueuedPCM.dropFirst(head).first?.first, 2)
        transport.consume([.interrupted], from: socket)
        audio.onPlaybackProgress?(0, 0)
        XCTAssertEqual(pending, 0)
        transport.consume([.audioChunk(Data([7, 0]))], from: socket)
        XCTAssertEqual(audio.enqueuedPCM.last, Data([7, 0]))
    }

    func testDashScopeHandshakeVADAndToolRoundTrip() async throws {
        let socket = MockGeminiLiveSocket()
        let audio = MockGeminiLiveAudioEngine()
        let executor = MockGeminiDelegationExecutor()
        let transport = DashScopeRealtimeVoiceTransport(configurationProvider: {
            .init(providerId: "test", providerName: "test", apiKey: "secret", baseUrl: "")
        }, delegationExecutor: executor, options: .init(), instructions: "persona", webSocketFactory: { socket }, audioEngine: audio)
        defer { transport.stop() }
        var turns: [String] = []
        var userPreview = ""
        var acknowledged = false
        transport.attach(callbacks: .init(onAssistantTextDelta: { _ in }, onAssistantTurnCompleted: {},
            onAssistantTurnFailed: { _ in }, onStatusChanged: { _, _ in },
            onUserTranscriptDelta: { _, delta in userPreview += delta },
            onUserTurnCompleted: { _, text in turns.append(text) },
            onAssistantTranscriptCompleted: { text, ack in turns.append(text); acknowledged = ack }))
        let start = Task { try await transport.start() }
        try await waitUntil { socket.connectedURL != nil }
        XCTAssertEqual(socket.connectedURL?.absoluteString, "wss://dashscope.aliyuncs.com/api-ws/v1/realtime?model=qwen-audio-3.1-realtime-flash")
        XCTAssertEqual(socket.connectedHeaders["Authorization"], "Bearer secret")
        XCTAssertTrue(socket.sentObjects.isEmpty)
        socket.emitJSON(["type": "session.created"])
        try await waitUntil { socket.sentObjects.count == 1 }
        let config = try XCTUnwrap(socket.sentObjects.first?["session"] as? [String: Any])
        XCTAssertEqual(config["voice"] as? String, "longanqian_v3.1")
        let omni = DashScopeRealtimeWire.session(.init(model: "qwen3.8-omni-flash-realtime"), instructions: "", allowChat: true)
        let omniSession = try XCTUnwrap(omni["session"] as? [String: Any])
        let omniAudio = try XCTUnwrap(omniSession["audio"] as? [String: [String: Any]])
        XCTAssertEqual(omniAudio["output"]?["voice"] as? String, "Tina")
        XCTAssertEqual((omniAudio["input"]?["format"] as? [String: Any])?["sample_rate"] as? Int, 16_000)
        XCTAssertEqual((omniAudio["output"]?["format"] as? [String: Any])?["sample_rate"] as? Int, 24_000)
        XCTAssertEqual(config["instructions"] as? String, "persona")
        XCTAssertEqual(config["input_audio_format"] as? String, "pcm")
        XCTAssertEqual(config["output_audio_format"] as? String, "pcm")
        XCTAssertNil(config["enable_search"])
        XCTAssertEqual((config["tools"] as? [[String: Any]])?.count, 3)
        XCTAssertEqual((config["turn_detection"] as? [String: String])?["type"], "smart_turn_v2")
        XCTAssertEqual((omniSession["turn_detection"] as? [String: String])?["type"], "semantic_vad")
        for item in [config, omniSession] {
            let tools = try XCTUnwrap(item["tools"] as? [[String: Any]])
            let function = try XCTUnwrap(tools.first?["function"] as? [String: Any])
            XCTAssertEqual(function["name"] as? String, "delegate_to_main_brain")
            XCTAssertNotNil(function["parameters"])
            XCTAssertNil(tools.first?["name"])
        }
        XCTAssertTrue(DashScopeRealtimeWire.rejectsSemanticVAD(["param": "semantic_vad"]))
        socket.emitJSON(["type": "error", "error": ["message": "smart_turn_v2 not supported"]])
        try await waitUntil { socket.sentObjects.count == 2 }
        let retry = try XCTUnwrap(socket.sentObjects.last?["session"] as? [String: Any])
        XCTAssertEqual((retry["turn_detection"] as? [String: String])?["type"], "server_vad")
        XCTAssertFalse(audio.started)
        socket.emitJSON(["type": "session.updated"])
        try await start.value
        let pcm = Data([1, 0, 2, 0])
        audio.onMicPCM16kChunk?(pcm, 0.4)
        try await waitUntil { socket.sentObjects.last?["type"] as? String == "input_audio_buffer.append" }
        XCTAssertEqual(socket.sentObjects.last?["audio"] as? String, pcm.base64EncodedString())
        for type in ["response.audio.delta", "response.output_audio.delta"] {
            socket.emitJSON(["type": type, "delta": pcm.base64EncodedString()])
        }
        XCTAssertEqual(audio.enqueuedPCM, [pcm, pcm])
        socket.emitJSON(["type": "input_audio_buffer.speech_started"])
        XCTAssertEqual(audio.flushCount, 1)
        socket.emitJSON(["type": "conversation.item.input_audio_transcription.delta", "delta": "你好"])
        socket.emitJSON(["type": "conversation.item.input_audio_transcription.completed", "transcript": "你好"])
        socket.emitJSON(["type": "response.audio_transcript.delta", "delta": "收到"])
        socket.emitJSON(["type": "response.audio_transcript.done", "transcript": "收到"])
        XCTAssertEqual(turns, ["你好", "收到"])
        socket.emitJSON(["type": "response.function_call_arguments.done", "call_id": "c1",
                         "name": "delegate_to_main_brain", "arguments": #"{"task":"日程"}"#])
        try await waitUntil { socket.sentObjects.last?["type"] as? String == "response.create" }
        XCTAssertEqual(executor.executedPrompts, ["日程"])
        let item = try XCTUnwrap(socket.sentObjects.dropLast().last?["item"] as? [String: String])
        XCTAssertEqual(item["type"], "function_call_output")
        XCTAssertEqual(item["call_id"], "c1")
        XCTAssertEqual(item["output"], "ok")
        userPreview = ""
        transport.setInputMuted(true)
        transport.beginRingAudio()
        let preview = "conversation.item.input_audio_transcription.delta"
        socket.emitJSON(["type":preview, "text":"早", "stash":"上"])
        socket.emitJSON(["type":preview, "text":"早上", "stash":"好"])
        XCTAssertTrue(transport.finishRingAudio())
        try await waitUntil { socket.sentObjects.last?["type"] as? String == "input_audio_buffer.append" }
        let silence = try XCTUnwrap(socket.sentObjects.last?["audio"] as? String)
        XCTAssertEqual(Data(base64Encoded: silence), Data(repeating: 0, count: 32_000))
        XCTAssertEqual(userPreview, "早上好")
        socket.emitJSON(["type":"conversation.item.input_audio_transcription.completed", "transcript":"早上好呀"])
        socket.emitJSON(["type":"response.audio.delta", "delta":"AQI="])
        socket.emitJSON(["type":"response.done"])
        XCTAssertEqual(turns, ["你好", "收到", "早上好呀"])
        userPreview = ""
        socket.emitJSON(["type":"conversation.item.input_audio_transcription.text", "text":"再", "stash":"见"])
        XCTAssertEqual(userPreview, "再见")
        XCTAssertEqual(turns.count, 3)
        socket.emitJSON(["type":"conversation.item.input_audio_transcription.completed", "transcript":"再见"])
        XCTAssertEqual(turns, ["你好", "收到", "早上好呀", "再见"])

        socket.emitJSON(["type":"response.audio.delta", "delta":"AQI="])
        socket.emitJSON(["type":"response.audio_transcript.delta", "delta":"稍等"])
        socket.emitJSON(["type":"response.function_call_arguments.done", "call_id":"c2",
                         "name":"delegate_to_main_brain", "arguments":#"{"task":"天气"}"#])
        try await waitUntil { executor.executedPrompts.count == 2 && !transport.hasActiveDelegation }
        transport.interruptPlayback()
        socket.emitJSON(["type":"response.audio_transcript.done", "transcript":"稍等，马上就好"])
        XCTAssertTrue(acknowledged)
        XCTAssertEqual(turns.last, "") // The session must finalize only its buffered prefix.
    }

    func testDuplexInteractionAudioOverlapReconnectAndComplete() async throws {
        var sockets: [MockGeminiLiveSocket] = []
        var requests: [URLRequest] = []
        let audio = MockGeminiLiveAudioEngine()
        let executor = MockGeminiDelegationExecutor()
        let transport = GeminiLiveVoiceTransport(configurationProvider: {
            .init(providerId: "test", providerName: "test", apiKey: "fixture", baseUrl: "https://relay.test/proxy/v1beta")
        }, delegationExecutor: executor, model: .duplex, customVoice: "voicekey_private",
        createInteraction: { requests.append($0); return "abc" }, instructions: "Amber",
        webSocketFactory: { let socket = MockGeminiLiveSocket(); sockets.append(socket); return socket }, audioEngine: audio)
        defer { transport.stop() }
        var transcripts: [String] = []
        var disconnects = [String]()
        transport.attach(callbacks: .init(onAssistantTextDelta: { _ in }, onAssistantTurnCompleted: {},
            onAssistantTurnFailed: { _ in }, onStatusChanged: { _, _ in },
            onUserTurnCompleted: { _, text in transcripts.append(text) },
            onAssistantTranscriptCompleted: { text, _ in transcripts.append(text) },
            onUnexpectedDisconnect: { reason, _ in disconnects.append(reason) }))
        func connect() async throws -> MockGeminiLiveSocket {
            let index = sockets.count
            let task = Task { try await transport.start() }
            try await waitUntil { sockets.count > index && !sockets[index].sentObjects.isEmpty }
            let socket = try XCTUnwrap(sockets.last)
            XCTAssertEqual(socket.connectedURL?.absoluteString, "wss://relay.test/proxy/v1beta/interactions/live")
            XCTAssertEqual(socket.connectedHeaders["x-goog-api-key"], "fixture")
            XCTAssertEqual(socket.sentObjects.first as? [String: String], ["event_type": "interaction.connect", "id": "abc"])
            socket.emitJSON(["event_type": "interaction.connected"])
            try await task.value
            return socket
        }
        let socket = try await connect()
        let req = try XCTUnwrap(requests.first)
        XCTAssertEqual(req.url?.absoluteString, "https://relay.test/proxy/v1beta/interactions")
        XCTAssertEqual(req.value(forHTTPHeaderField: "x-goog-api-key"), "fixture")
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(req.httpBody)) as? [String: Any])
        XCTAssertEqual(body["store"] as? Bool, false)
        XCTAssertEqual(body["model"] as? String, "gemini-live-duplex-1")
        let config = try XCTUnwrap(body["generation_config"] as? [String: Any])
        XCTAssertEqual(config["thinking_level"] as? String, "medium")
        XCTAssertEqual(config["speech_config"] as? [[String: String]], [["voice": "Fola"]])
        transport.setInputMuted(true)
        try await waitUntil { socket.sentObjects.count > 1 }
        XCTAssertEqual(socket.sentObjects[1]["data"] as? String, Data(repeating: 0, count: 6400).base64EncodedString())
        transport.setInputMuted(false)
        let pcm = Data([1, 0, 2, 0])
        socket.emitJSON(["events": [
            ["event_type": "output.audio.append", "data": "AAAAAA=="],
            ["event_type": "output.audio.append", "data": pcm.base64EncodedString()],
            ["event_type": "output.transcript.start", "transcript_id": "m", "source": "model"],
            ["event_type": "output.transcript.delta", "transcript_id": "m", "text": "听"],
            ["event_type": "output.transcript.start", "transcript_id": "u", "source": "user"],
            ["event_type": "output.transcript.delta", "transcript_id": "u", "text": "嗯"],
            ["event_type": "output.transcript.stop", "transcript_id": "u"],
            ["event_type": "output.transcript.stop", "transcript_id": "m"]
        ]])
        audio.onMicPCM16kChunk?(pcm, 1)
        XCTAssertEqual(audio.enqueuedPCM, [pcm])
        XCTAssertEqual(audio.flushCount, 0)
        XCTAssertEqual(transcripts, ["嗯", "听"])
        transport.interruptPlayback()
        socket.emitJSON(["event_type":"output.audio.append", "data":pcm.base64EncodedString()])
        XCTAssertEqual(audio.enqueuedPCM, [pcm, pcm])
        socket.emitJSON(["event_type": "function_call", "call_id": "task", "name": "delegate_to_main_brain", "arguments": ["task": "查"]])
        try await waitUntil { socket.sentObjects.contains { $0["event_type"] as? String == "function_result" } }
        XCTAssertEqual(executor.executedPrompts, ["查"])
        socket.emitJSON(["event_type": "interaction.requires_reconnection"])
        try await waitUntil { sockets.count == 2 && !sockets[1].sentObjects.isEmpty }
        XCTAssertEqual(socket.sentObjects.last?["event_type"] as? String, "interaction.disconnect")
        XCTAssertTrue(socket.closed)
        XCTAssertTrue(audio.started)
        XCTAssertTrue(disconnects.isEmpty)
        let second = try XCTUnwrap(sockets.last)
        XCTAssertEqual(second.sentObjects.first as? [String: String], ["event_type": "interaction.connect", "id": "abc"])
        second.emitJSON(["event_type": "interaction.connected"])
        second.failAudio = true
        transport.setInputMuted(true)
        try await waitUntil { !disconnects.isEmpty }
        XCTAssertTrue(second.closed)
        XCTAssertEqual(disconnects.count, 1)
        XCTAssertFalse(disconnects[0].contains("fixture"))
        transport.stopForReconnect()
        _ = try await connect()
        XCTAssertEqual(requests.count, 1)
        transport.stopForReconnect()
        let expired = Task { try await transport.start() }
        try await waitUntil { sockets.count == 4 && !sockets[3].sentObjects.isEmpty }
        sockets.last?.emitJSON(["event_type": "error", "error": ["message": "session_idle_timeout"]])
        do {
            try await expired.value
            XCTFail("Expired interaction must not be accepted")
        } catch let GeminiLiveError.connectionClosed(message, recoverable) {
            XCTAssertTrue(message.contains("session_idle_timeout"))
            XCTAssertTrue(recoverable)
        }
        let rebuilt = try await connect()
        XCTAssertEqual(requests.count, 2)
        transport.stop()
        try await waitUntil { rebuilt.closed }
        XCTAssertEqual(rebuilt.sentObjects.last?["event_type"] as? String, "interaction.complete")
        let allowed = ["interaction.connect", "interaction.disconnect", "interaction.complete", "input.audio.append", "function_result"]
        XCTAssertTrue(sockets.flatMap(\.sentObjects).allSatisfy { allowed.contains($0["event_type"] as? String ?? "") })
    }

    private func waitUntil(
        timeoutSeconds: TimeInterval = 2.0,
        condition: @escaping @MainActor () -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while !condition() {
            if Date() > deadline {
                XCTFail("Timed out waiting for Gemini Live condition")
                return
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}

// MARK: - Test Doubles

@MainActor
private struct GrantedGeminiMicrophone: VoiceCallPermissionChecking {
    func ensurePermissions(requireSpeechRecognition: Bool) async -> (granted: Bool, message: String?, needsSettings: Bool) {
        XCTAssertFalse(requireSpeechRecognition)
        return (true, nil, false)
    }

    func openAppSettings() {}
}

@MainActor
private struct SkipPermissionPromptChecker: VoiceCallPermissionChecking {
    func ensurePermissions(requireSpeechRecognition: Bool) async -> (granted: Bool, message: String?, needsSettings: Bool) {
        XCTFail("Missing Gemini credentials must be handled before requesting microphone permission")
        return (false, nil, false)
    }

    func openAppSettings() {}
}


@MainActor
final class MockGeminiLiveSocket: GeminiLiveWebSocketTransporting {
    var onMessage: ((Data) -> Void)?
    var onClosed: ((String, Bool) -> Void)?
    var connectedURL: URL?
    var connectedHeaders: [String: String] = [:]
    var sentObjects: [[String: Any]] = []
    var closed = false
    var acknowledgeSetupImmediately = false
    var failAudio = false

    func connect(url: URL, headers: [String: String]) async throws {
        connectedURL = url
        connectedHeaders = headers
    }

    func send(jsonObject: [String: Any]) async throws {
        if failAudio, jsonObject["event_type"] as? String == "input.audio.append" {
            throw GeminiLiveError.connectionClosed("send failed fixture", recoverable: true)
        }
        sentObjects.append(jsonObject)
        if acknowledgeSetupImmediately, jsonObject["event_type"] as? String == "interaction.connect" {
            emitJSON(["event_type": "interaction.connected"])
        }
        if acknowledgeSetupImmediately, jsonObject["setup"] != nil { emitJSON(["setupComplete": [:]]) }
    }

    func close() {
        closed = true
    }

    func emitJSON(_ object: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: object) else { return }
        onMessage?(data)
    }

    func delegate(_ ids: [String]) {
        let calls: [[String: Any]] = ids.map { ["name": "delegate_to_main_brain", "id": $0, "args": ["task": $0]] }
        emitJSON(["toolCall": ["functionCalls": calls]])
    }

    var responses: [[String: Any]] {
        sentObjects.compactMap { $0["toolResponse"] as? [String: Any] }
            .flatMap { $0["functionResponses"] as? [[String: Any]] ?? [] }
    }
}

@MainActor
final class MockGeminiLiveAudioEngine: GeminiLiveAudioEngine {
    var onPlaybackProgress: ((Int, Int) -> Void)?
    var onRecoveryFailed: (() -> Void)?
    var onMicPCM16kChunk: ((Data, Float) -> Void)?
    var onOutputLevelChanged: ((Float) -> Void)?
    var onRouteChanged: ((VoiceAudioRoute) -> Void)?
    var onAudioInterruptionChanged: ((Bool) -> Void)?

    var started = false
    var muted = false
    var nearFieldMode: CompanionNearFieldMode = .off
    func setNearFieldMode(_ mode: CompanionNearFieldMode) { nearFieldMode = mode }
    var enqueuedPCM: [Data] = []
    var flushCount = 0

    func start() throws { started = true }
    func stop() { started = false }
    func enqueuePCM24k(_ pcmData: Data) { enqueuedPCM.append(pcmData) }
    func flushPlayback() { flushCount += 1 }
    func setInputMuted(_ muted: Bool) { self.muted = muted }
    func setRemoteVolume(_ value: Double) {}
    func toggleSpeakerRoute() {}
    func currentAudioRoute() -> VoiceAudioRoute { .speaker }
}

@MainActor
final class MockGeminiDelegationExecutor: CodexRealtimeDelegationExecuting {
    var executedPrompts: [String] = []
    var nextResult = CodexRealtimeDelegationOutcome(text: "ok")
    var holdNextResult = false
    var progress: String?
    var cancelCount = 0
    var heldResult: CheckedContinuation<Void, Never>?

    func executeDelegation(prompt: String, onStatus: @escaping @MainActor (String?) -> Void) async throws -> String {
        executedPrompts.append(prompt)
        return nextResult.text
    }

    func executeDelegationWithOutcome(
        itemId: String,
        prompt: String,
        onStatus: @escaping @MainActor (String?) -> Void
    ) async throws -> CodexRealtimeDelegationOutcome {
        executedPrompts.append(prompt)
        if let progress { onStatus(progress) }
        if holdNextResult {
            holdNextResult = false
            await withCheckedContinuation { heldResult = $0 }
            heldResult = nil
        }
        return nextResult
    }

    func cancelActiveDelegation() {
        cancelCount += 1
        let pending = heldResult
        heldResult = nil
        pending?.resume()
    }
}
