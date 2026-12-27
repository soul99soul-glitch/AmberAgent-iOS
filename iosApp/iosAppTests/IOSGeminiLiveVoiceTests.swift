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
            "Kore", "Puck", "Charon", "Fenrir", "Aoede", "Leda", "Zephyr", "Orus"
        ])

        let setupObj = GeminiLiveWireProtocol.buildSetupMessage(
            model: GeminiLiveModel.standard.rawValue,
            voice: .aoede,
            instructions: "你是 Amber。",
            resumptionHandle: "handle-abc"
        )
        let setup = try XCTUnwrap(setupObj["setup"] as? [String: Any])
        XCTAssertEqual(setup["model"] as? String, "models/gemini-3.8-live")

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
        XCTAssertEqual((setup["historyConfig"] as? [String: Bool])?["initialHistoryInClientContent"], true)
        let history = try XCTUnwrap(firstSocket.sentObjects.last?["clientContent"] as? [String: Any])
        XCTAssertEqual(history["turnComplete"] as? Bool, true)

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

    private func startLiveCall(store: IOSConversationStore? = nil) async throws -> (
        VoiceCallSession, ChatViewModel, MockGeminiLiveSocket, MockGeminiLiveAudioEngine, MockGeminiDelegationExecutor
    ) {
        let settings = makeIsolatedSettingsStore()
        try settings.saveGeminiLiveConfiguration(apiKey: "test-key", baseUrl: "https://example.test/gemini")
        var preferences = settings.voiceSettings
        preferences.callEngineMode = .geminiLive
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
            delegationExecutor: executor, instructions: "Amber", webSocketFactory: { socket }, audioEngine: audio
        )
        let session = VoiceCallSession(
            permissionChecker: GrantedGeminiMicrophone(), transportFactory: { transport }, postCallDigestEnabled: false
        )
        await session.startCall(viewModel: vm, sharedSettings: settings)
        XCTAssertEqual(session.phase, .listening)
        return (session, vm, socket, audio, executor)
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
        let (session, vm, socket, _, executor) = try await startLiveCall()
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
        XCTAssertTrue(session.isActive)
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

    func connect(url: URL, headers: [String: String]) async throws {
        connectedURL = url
        connectedHeaders = headers
    }

    func send(jsonObject: [String: Any]) async throws {
        sentObjects.append(jsonObject)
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
