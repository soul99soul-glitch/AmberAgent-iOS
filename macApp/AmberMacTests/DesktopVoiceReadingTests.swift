import AVFoundation
import Foundation
import XCTest
@testable import AmberMac

@MainActor
final class DesktopVoiceReadingTests: XCTestCase {
    private var tempDir: URL!

    override func setUp() async throws {
        try await super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("amber-mac-voice-reading-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        VoiceCallRuntimeRegistry.shared.resetForTesting()
        if let tempDir { try? FileManager.default.removeItem(at: tempDir) }
        try await super.tearDown()
    }

    // MARK: - Markdown Cleanup, 400-600 Chunking, Commands & Progress

    func testReadingMarkdownCleanupAndSentenceBoundaries() {
        XCTAssertEqual(
            DesktopVoiceReading.split("# 第一章\n\n> **月光**和[星星](https://example.org)\n---\n_夜_ *风* `雨`"),
            ["第一章\n\n月光和星星\n\n夜 风 雨"]
        )
        let sentence = String(repeating: "风", count: 95) + "。"
        let text = String(repeating: sentence, count: 15)
        let pieces = DesktopVoiceReading.split(text)
        XCTAssertEqual(pieces.joined(), text)
        XCTAssertEqual(pieces.count, 3)
        XCTAssertTrue(pieces.allSatisfy { $0.hasSuffix("。") && $0.count <= 600 })

        let longSentence = String(repeating: "花", count: 630) + "。"
        XCTAssertEqual(DesktopVoiceReading.split(longSentence), [longSentence])
    }

    func testClosingPunctuationDoesNotMergeSeparateSentences() {
        let sentence = "「" + String(repeating: "月", count: 350) + "。」"
        XCTAssertEqual(DesktopVoiceReading.split(sentence + sentence), [sentence, sentence])
    }

    func testInterruptReadingMutesRealtimeAudioBeforeTypedReply() async throws {
        let workspace = makeWorkspace()
        let transport = StubReadingVoiceTransport()
        transport.handlesFullDuplexAudio = true
        let session = DesktopVoiceCallSession(permissionChecker: StubReadingPermissionChecker(),
            audioPipeline: StubReadingAudioPipeline(), transportFactory: { transport }, sleepPreventer: StubReadingSleepPreventer())
        await session.startCall(workspace: workspace)
        defer { session.endCall() }
        XCTAssertTrue(session.sendCallText("读：" + String(repeating: "光", count: 240)))
        for _ in 0..<60 where transport.contexts.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        transport.callbacks?.onAssistantTextDelta("光")
        XCTAssertTrue(session.sendCallText("解释一下"))
        XCTAssertEqual(transport.interruptions, 1)
        XCTAssertEqual(session.reading.state, .pausedForChat)
        XCTAssertTrue(session.isActive)
    }

    func testReadingCommandsAndProgressStrings() {
        for word in ["继续念", "继续读！", "接着念。", "接着读", "继续朗读"] {
            XCTAssertEqual(DesktopVoiceReading.command(word), .resume)
        }
        for word in ["重念这段", "重读这段", "再念一遍", "再读一遍！"] {
            XCTAssertEqual(DesktopVoiceReading.command(word), .repeatChunk)
        }
        for word in ["下一段", "跳过", "跳过这段。"] {
            XCTAssertEqual(DesktopVoiceReading.command(word), .skip)
        }
        for word in ["停止朗读", "别念了", "别读了", "停止阅读"] {
            XCTAssertEqual(DesktopVoiceReading.command(word), .stop)
        }
        XCTAssertNil(DesktopVoiceReading.command("这是谁"))

        var state = DesktopVoiceReading()
        XCTAssertNil(state.progress)
        state.start(title: "月色", chunks: ["甲", "乙"])
        XCTAssertEqual(state.progress, "朗读《月色》1/2 · 随时插话可暂停")
        state.pause()
        XCTAssertEqual(state.progress, "朗读《月色》1/2 · 已暂停")
        state.apply(.skip)
        XCTAssertEqual(state.progress, "朗读《月色》2/2 · 随时插话可暂停")
        state.apply(.skip)
        XCTAssertEqual(state.state, .completed)
        XCTAssertEqual(state.progress, "朗读《月色》2/2 · 已读完")
    }

    // MARK: - Security Boundary for Preserved Attachment Reload

    func testReadingSourceReloadsOnlyPreservedAttachmentDirectory() throws {
        let allowedRoot = tempDir.appendingPathComponent("AmberMacAttachments", isDirectory: true)
        let uuidFolder = allowedRoot.appendingPathComponent(UUID().uuidString.lowercased(), isDirectory: true)
        try FileManager.default.createDirectory(at: uuidFolder, withIntermediateDirectories: true)
        let preservedFile = uuidFolder.appendingPathComponent("story.md")
        try Data("# 完整章节\n\n这是完整正文。".utf8).write(to: preservedFile)

        // Valid preserved copy under <allowedRoot>/<uuid>/<name> reloads full text
        let safeSource = DesktopVoiceReading.Source(name: "story.md", preview: "仅预览", path: preservedFile.path)
        XCTAssertEqual(safeSource.load(allowedRoot: allowedRoot), ["完整章节\n\n这是完整正文。"])

        // Arbitrary outside file MUST NOT be read — falls back safely to preview
        let secretFile = tempDir.appendingPathComponent("secret.md")
        try Data("SECRET_SHOULD_NOT_LOAD".utf8).write(to: secretFile)
        let unsafeSource = DesktopVoiceReading.Source(name: "secret.md", preview: "仅预览", path: secretFile.path)
        XCTAssertEqual(unsafeSource.load(allowedRoot: allowedRoot), ["仅预览"])

        let alias = uuidFolder.appendingPathComponent("alias.md")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: secretFile)
        let linked = DesktopVoiceReading.Source(name: "alias.md", preview: "仅预览", path: alias.path)
        XCTAssertEqual(linked.load(allowedRoot: allowedRoot), ["仅预览"])

        let forged = tempDir.appendingPathComponent(uuidFolder.lastPathComponent).appendingPathComponent("story.md")
        XCTAssertEqual(DesktopVoiceReading.Source(name: "story.md", preview: "仅预览", path: forged.path)
            .load(allowedRoot: allowedRoot), ["仅预览"])

        // Traversal path inside allowedRoot MUST NOT escape
        let traversalSource = DesktopVoiceReading.Source(
            name: "secret.md",
            preview: "仅预览",
            path: uuidFolder.appendingPathComponent("../../secret.md").path
        )
        XCTAssertEqual(traversalSource.load(allowedRoot: allowedRoot), ["仅预览"])
    }

    // MARK: - Mid-Call Text Input & Reading Control on DesktopVoiceCallSession

    func testMidCallTypedMessageUsesCallTransportInRealtimeAndCascadedModes() async throws {
        for realtime in [true, false] {
            let workspace = makeWorkspace()
            let transport = StubReadingVoiceTransport()
            transport.handlesFullDuplexAudio = realtime
            let session = DesktopVoiceCallSession(
                permissionChecker: StubReadingPermissionChecker(),
                audioPipeline: StubReadingAudioPipeline(),
                asrFactory: { _ in StubReadingASRService() },
                transportFactory: { transport },
                sleepPreventer: StubReadingSleepPreventer()
            )
            await session.startCall(workspace: workspace)
            defer { session.endCall() }

            XCTAssertTrue(session.sendCallText("用一句话回答"))
            try await Task.sleep(for: .milliseconds(50))
            let messages = workspace.selectedConversation?.messages ?? []
            XCTAssertEqual(messages.filter { $0.role == .user && $0.text == "用一句话回答" }.count, 1)
            XCTAssertTrue(workspace.activeTasks.isEmpty)
            if realtime {
                XCTAssertTrue(transport.contexts.last?.contains("用一句话回答") == true)
                XCTAssertEqual(transport.channels.last, .speakable)
            } else {
                XCTAssertEqual(transport.submittedUtterances, ["用一句话回答"])
            }
        }
    }

    func testReadingBargeInPauseResumeCommandsAndPreviousDocumentLookup() async throws {
        let workspace = makeWorkspace()
        let transport = StubReadingVoiceTransport()
        transport.handlesFullDuplexAudio = true
        let session = DesktopVoiceCallSession(
            permissionChecker: StubReadingPermissionChecker(),
            audioPipeline: StubReadingAudioPipeline(),
            transportFactory: { transport },
            sleepPreventer: StubReadingSleepPreventer()
        )
        await session.startCall(workspace: workspace)
        defer { session.endCall() }

        let novelText = ["甲", "乙", "丙"].map { String(repeating: $0, count: 420) + "。" }.joined(separator: "\n\n")
        let doc = DesktopImportedDocument(
            id: UUID(),
            name: "月色.md",
            sourceURL: nil,
            kind: .text,
            byteCount: novelText.utf8.count,
            text: novelText,
            image: nil,
            pageCount: nil,
            note: nil
        )
        XCTAssertTrue(session.sendCallText("", document: doc))
        for _ in 0..<60 where transport.contexts.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(session.reading.title, "月色")
        XCTAssertEqual(session.reading.chunks.count, 3)
        XCTAssertEqual(session.reading.state, .reading)
        XCTAssertTrue(transport.contexts.last?.contains("甲") == true)

        // Chunk finishes -> advances to index 1
        transport.callbacks?.onAssistantTranscriptCompleted?("甲", false)
        try await Task.sleep(for: .milliseconds(700))
        XCTAssertEqual(session.reading.currentIndex, 1)
        XCTAssertTrue(transport.contexts.last?.contains("乙") == true)

        // Spoken barge-in pauses reading at index 1
        transport.callbacks?.onUserTranscriptDelta?("u1", "等一下")
        XCTAssertEqual(session.reading.state, .pausedForChat)
        XCTAssertEqual(session.reading.currentIndex, 1)

        // Resume command restores reading at index 1
        transport.callbacks?.onUserTurnCompleted?("u1", "接着读")
        XCTAssertEqual(session.reading.state, .reading)
        XCTAssertEqual(session.reading.currentIndex, 1)

        // Mid-call non-command text pauses reading & sends to realtime channel
        XCTAssertTrue(session.sendCallText("这段的主角是谁？"))
        XCTAssertEqual(session.reading.state, .pausedForChat)
        XCTAssertEqual(session.reading.currentIndex, 1)

        // Repeat / skip / complete / stop commands via mid-call text
        XCTAssertTrue(session.sendCallText("重念这段"))
        XCTAssertEqual(session.reading.state, .reading)
        XCTAssertEqual(session.reading.currentIndex, 1)

        XCTAssertTrue(session.sendCallText("下一段"))
        XCTAssertEqual(session.reading.currentIndex, 2)

        XCTAssertTrue(session.sendCallText("跳过"))
        XCTAssertEqual(session.reading.state, .completed)

        XCTAssertTrue(session.sendCallText("别念了"))
        XCTAssertEqual(session.reading.state, .idle)

        // Re-trigger reading from previously sent document in chat history
        transport.callbacks?.onUserTurnCompleted?("u2", "念一下我刚发的小说")
        for _ in 0..<60 where session.reading.state == .idle {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(session.reading.title, "月色")
        XCTAssertEqual(session.reading.state, .reading)
    }

    // MARK: - Test Helpers

    private func makeWorkspace() -> DesktopWorkspace {
        let defaults = UserDefaults(suiteName: "amber.mac.voice.reading.\(UUID().uuidString)")!
        let settings = DesktopSettings(
            defaults: defaults,
            credentials: DesktopMemoryCredentials(),
            voiceSecrets: DesktopMemoryVoiceSecretStore()
        )
        let conversation = DesktopConversation(title: "语音朗读测试")
        return DesktopWorkspace(
            settings: settings,
            storage: DesktopMemoryConversationStorage([conversation]),
            provider: StubReadingTextProvider(),
            initialConversations: [conversation]
        )
    }
}

@MainActor
private final class StubReadingTextProvider: DesktopTextProvider {
    func start(configuration: DesktopProviderConfiguration, apiKey: String, messages: [DesktopMessage], responseID: UUID) throws -> DesktopGeneration {
        let gen = DesktopGeneration()
        gen.yield(.complete)
        return gen
    }
    func start(configuration: DesktopProviderConfiguration, apiKey: String, messages: [DesktopMessage], responseID: UUID, context: DesktopRunContext) throws -> DesktopGeneration {
        try start(configuration: configuration, apiKey: apiKey, messages: messages, responseID: responseID)
    }
}

@MainActor
private struct StubReadingPermissionChecker: DesktopVoiceCallPermissionChecking {
    func ensurePermissions(requireSpeechRecognition: Bool) async -> (granted: Bool, message: String?, needsSettings: Bool) {
        (true, nil, false)
    }
    func openSystemSettings() {}
}

@MainActor
private final class StubReadingAudioPipeline: DesktopVoiceAudioPipelineControlling {
    var onAudioBuffer: ((AVAudioPCMBuffer) -> Void)?
    var onInputLevelChanged: ((Float) -> Void)?
    var onSpeechActivityChanged: ((Bool) -> Void)?
    var onBargeInDetected: (() -> Void)?
    var onRouteChanged: ((VoiceAudioRoute) -> Void)?
    var onEngineRecovered: (() -> Void)?
    var onSessionInterrupted: ((Bool) -> Void)?
    var currentRoute: VoiceAudioRoute = .speaker
    var supportsAutomaticBargeIn: Bool = true
    var isMuted: Bool = false
    func start() async throws {}
    func stop() {}
    func setMuted(_ muted: Bool) { isMuted = muted }
    func setAgentSpeaking(_ speaking: Bool, allowAutoBargeIn: Bool) {}
    func playReadyCue() {}
    func playSubtleThinkingCue() {}
}

@MainActor
private final class StubReadingASRService: VoiceASRServiceProtocol {
    var onPartialTranscript: ((String) -> Void)?
    var onFinalTranscript: ((String) -> Void)?
    var onError: ((String) -> Void)?
    var onFallbackToSystemRequested: ((String) -> Void)?
    var usesPreRollBargeIn: Bool { false }
    func setPushToTalkMode(_ enabled: Bool) {}
    func setAgentSpeaking(_ speaking: Bool, allowAutoBargeIn: Bool) {}
    func setEndpointSilenceFloor(_ seconds: TimeInterval) {}
    func startListening(languageCode: String) {}
    func appendAudioBuffer(_ buffer: AVAudioPCMBuffer) {}
    func notifySpeechActivity(_ isSpeaking: Bool) {}
    func notifyBargeInDetected() {}
    func commitNow() {}
    func stopListening() {}
    func teardown() {}
}

private final class StubReadingSleepPreventer: DesktopVoiceCallSleepPreventing, @unchecked Sendable {
    func begin() {}
    func end() {}
}

@MainActor
private final class StubReadingVoiceTransport: VoiceCallTransport {
    let transportName = "stub-reading-transport"
    var handlesFullDuplexAudio = false
    var callbacks: VoiceCallTransportCallbacks?
    var submittedUtterances: [String] = []
    var contexts: [String] = []
    var channels: [CodexRealtimeContextAppendChannel?] = []

    func attach(callbacks: VoiceCallTransportCallbacks) { self.callbacks = callbacks }
    func start() async throws {}
    func setInputMuted(_ muted: Bool) {}
    func submitUserUtterance(_ text: String) async throws { submittedUtterances.append(text) }
    func injectRealtimeContext(_ text: String, channel: CodexRealtimeContextAppendChannel?) async throws {
        contexts.append(text)
        channels.append(channel)
    }
    var interruptions = 0
    func interruptPlayback() { interruptions += 1 }
    func cancelCurrentTurn() {}
    func stop() {}
}
