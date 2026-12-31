import XCTest
@testable import AmberMac

extension DesktopVoiceAndRealtimeTests {
    @MainActor private final class CallClock {
        var elapsed: TimeInterval = 0
        var now: Date { Date(timeIntervalSinceReferenceDate: elapsed) }
    }

    private func startSilenceCall(realtime: Bool) async -> (
        DesktopWorkspace, CallClock, StubCascadedTransport, StubSpeechBackend
    ) {
        let settings = makeSettings()
        let clock = CallClock()
        let transport = StubCascadedTransport()
        transport.handlesFullDuplexAudio = realtime
        let backend = StubSpeechBackend()
        backend.holdPlayback = true
        let session = DesktopVoiceCallSession(
            permissionChecker: StubPermissionChecker(granted: true, message: nil, needsSettings: false),
            audioPipeline: StubAudioPipeline(), asrFactory: { _ in StubASRService() },
            transportFactory: { transport }, now: { clock.now })
        let conversation = DesktopConversation()
        let workspace = DesktopWorkspace(settings: settings, storage: DesktopMemoryConversationStorage([conversation]),
            provider: StubTextProvider(), initialConversations: [conversation],
            speech: DesktopSpeechPlayer(settings: settings, backend: backend), voiceCall: session)
        await session.startCall(workspace: workspace)
        return (workspace, clock, transport, backend)
    }

    func testDuplexSkipsTimedTextButReclaimsIdleCall() async throws {
        let (workspace, clock, transport, backend) = await startSilenceCall(realtime: true)
        let session = workspace.voiceCall
        defer { session.endCall() }
        transport.supportsTimedPrompt = false
        let callbacks = try XCTUnwrap(transport.callbacks)
        let status = try XCTUnwrap(callbacks.getCompanionStatus?())
        XCTAssertTrue(status.contains(#""supportsTimedPrompt":false"#))
        XCTAssertEqual(VoiceCallTool.resultStatus(try XCTUnwrap(callbacks.setCompanion?(.init(enabled: true)))), "unsupported_on_macos")
        for time in [150, 539, 540] {
            clock.elapsed = Double(time)
            session.pollProactiveVoice()
            await Task.yield()
            XCTAssertTrue(session.isActive)
            XCTAssertTrue(transport.proactive.isEmpty)
        }
        for _ in 0..<35 where session.isActive { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertFalse(session.isActive)
        XCTAssertTrue(backend.requests.isEmpty)
        XCTAssertTrue(transport.proactive.isEmpty)
    }

    func testClassicQuietCheckInDoesNotExtendDeadlineAndGoodbyeDrains() async throws {
        let (workspace, clock, transport, backend) = await startSilenceCall(realtime: false)
        let session = workspace.voiceCall
        defer { session.endCall() }
        clock.elapsed = 149
        session.handleCommittedUserTranscript("  ")
        session.pollProactiveVoice()
        XCTAssertTrue(backend.requests.isEmpty)
        clock.elapsed = 150
        session.pollProactiveVoice()
        XCTAssertEqual(backend.requests.count, 1)
        clock.elapsed = 170
        try XCTUnwrap(backend.heldCompletion)()
        clock.elapsed = 539
        session.pollProactiveVoice()
        XCTAssertEqual(backend.requests.count, 1)
        clock.elapsed = 540
        session.pollProactiveVoice()
        XCTAssertEqual(backend.requests.count, 2)
        XCTAssertTrue(backend.requests.last?.text.contains("挂") == true)
        XCTAssertTrue(transport.submittedTexts.isEmpty)
        try await Task.sleep(for: .milliseconds(950))
        XCTAssertTrue(session.isActive)
        while workspace.speech.isSpeaking { try XCTUnwrap(backend.heldCompletion)() }
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertTrue(session.isActive)
        for _ in 0..<30 where session.isActive { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertFalse(session.isActive)
    }

    func testClassicUserCanResumeDuringAutomaticGoodbyeTail() async throws {
        let (workspace, clock, transport, backend) = await startSilenceCall(realtime: false)
        let session = workspace.voiceCall
        defer { session.endCall() }
        clock.elapsed = 540
        session.pollProactiveVoice()
        XCTAssertTrue(backend.requests.first?.text.contains("挂") == true)
        while workspace.speech.isSpeaking { try XCTUnwrap(backend.heldCompletion)() }
        session.handleCommittedUserTranscript("等一下，我还想问个问题")
        try await Task.sleep(for: .milliseconds(900))
        XCTAssertTrue(session.isActive)
        XCTAssertEqual(transport.submittedTexts, ["等一下，我还想问个问题"])
    }

    func testRealtimeSilenceDefersForApprovalDelegationAndAudio() async throws {
        let (workspace, clock, transport, _) = await startSilenceCall(realtime: true)
        let session = workspace.voiceCall
        defer { session.endCall() }
        let callbacks = try XCTUnwrap(transport.callbacks)
        let owner = try XCTUnwrap(session.callOwnerID)
        let run = try await workspace.agentTasks.begin(conversationID: owner, title: "测试", cancel: {})
        try await workspace.agentTasks.requestApproval(runID: run,
            approval: DesktopToolApproval(id: "call", name: "workspace_write", arguments: "{}", reason: "写文件"))
        clock.elapsed = 150
        session.pollProactiveVoice()
        await Task.yield()
        XCTAssertTrue(transport.proactive.isEmpty)
        await workspace.agentTasks.finish(run, status: .cancelled)
        clock.elapsed = 151
        session.pollProactiveVoice()
        for _ in 0..<20 where transport.proactive.isEmpty { await Task.yield() }
        XCTAssertEqual(transport.proactive.count, 1)
        clock.elapsed = 160
        callbacks.onAssistantTranscriptCompleted?("我还在呢", false)
        clock.elapsed = 540
        transport.hasActiveDelegation = true
        session.pollProactiveVoice()
        transport.hasActiveDelegation = false
        callbacks.onAudioLevelsChanged?(0.1, 0)
        session.pollProactiveVoice()
        callbacks.onAudioLevelsChanged?(0, 0.3)
        session.pollProactiveVoice()
        await Task.yield()
        XCTAssertEqual(transport.proactive.count, 1)
        callbacks.onAudioLevelsChanged?(0, 0)
        clock.elapsed = 541
        session.pollProactiveVoice()
        for _ in 0..<20 where transport.proactive.count < 2 { await Task.yield() }
        XCTAssertEqual(transport.proactive.count, 2)
        XCTAssertTrue(transport.proactive.last?.contains("挂") == true)
        callbacks.onAudioLevelsChanged?(0, 0.3)
        callbacks.onAssistantTranscriptCompleted?("我先挂了", false)
        try await Task.sleep(for: .milliseconds(1150))
        XCTAssertTrue(session.isActive)
        callbacks.onAudioLevelsChanged?(0, 0)
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertTrue(session.isActive)
        for _ in 0..<30 where session.isActive { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertFalse(session.isActive)
    }

    func testClassicUserAndNormalPlaybackRestartSilence() async throws {
        let (workspace, clock, transport, backend) = await startSilenceCall(realtime: false)
        let session = workspace.voiceCall
        defer { session.endCall() }
        clock.elapsed = 150
        session.pollProactiveVoice()
        try XCTUnwrap(backend.heldCompletion)()
        clock.elapsed = 530
        session.handleCommittedUserTranscript("接着聊聊")
        clock.elapsed = 900
        session.pollProactiveVoice()
        XCTAssertEqual(backend.requests.count, 1)
        transport.callbacks?.onAssistantTextDelta("好呀。")
        transport.callbacks?.onAssistantTurnCompleted()
        clock.elapsed = 1100
        session.pollProactiveVoice()
        XCTAssertEqual(backend.requests.count, 2)
        try XCTUnwrap(backend.heldCompletion)()
        clock.elapsed = 1249
        session.pollProactiveVoice()
        XCTAssertEqual(backend.requests.count, 2)
        clock.elapsed = 1250
        session.pollProactiveVoice()
        XCTAssertEqual(backend.requests.count, 3)
        XCTAssertFalse(backend.requests.last?.text.contains("挂") == true)
    }

    func testRealtimeTextTranscriptAndFileResetSilenceAndReadingDefers() async throws {
        let (workspace, clock, transport, _) = await startSilenceCall(realtime: true)
        let session = workspace.voiceCall
        defer { session.endCall() }
        let callbacks = try XCTUnwrap(transport.callbacks)
        clock.elapsed = 149
        XCTAssertTrue(session.sendCallText("继续"))
        clock.elapsed = 298
        session.pollProactiveVoice()
        callbacks.onUserTurnCompleted?("user", "新的问题")
        callbacks.onRealtimePhaseChanged?(.listening)
        clock.elapsed = 447
        session.pollProactiveVoice()
        callbacks.onAssistantTranscriptCompleted?("这是答案", false)
        clock.elapsed = 596
        session.pollProactiveVoice()
        let attachment = DesktopImportedDocument(id: UUID(), name: "资料.pdf", sourceURL: nil, kind: .pdf,
            byteCount: 6, text: "资料", image: nil, pageCount: nil, note: nil)
        XCTAssertTrue(session.sendCallText("", document: attachment))
        clock.elapsed = 745
        session.pollProactiveVoice()
        await Task.yield()
        XCTAssertTrue(transport.proactive.isEmpty)
        let document = DesktopImportedDocument(id: UUID(), name: "朗读.md", sourceURL: nil, kind: .text,
            byteCount: 6, text: "你好", image: nil, pageCount: nil, note: nil)
        XCTAssertTrue(session.sendCallText("", document: document))
        for _ in 0..<20 where session.reading.state != .reading { await Task.yield() }
        XCTAssertEqual(session.reading.state, .reading)
        clock.elapsed = 1300
        session.pollProactiveVoice()
        await Task.yield()
        XCTAssertTrue(transport.proactive.isEmpty)
        session.stopReading()
        session.pollProactiveVoice()
        for _ in 0..<20 where transport.proactive.isEmpty { await Task.yield() }
        XCTAssertTrue(transport.proactive.last?.contains("挂") == true)
        callbacks.onUserTurnCompleted?("new", "等下")
        callbacks.onAssistantTranscriptCompleted?("好", false)
        try await Task.sleep(for: .milliseconds(1150))
        XCTAssertTrue(session.isActive)
    }
}
