import AVFoundation
import os
import XCTest
@testable import AmberMac

@MainActor
final class DesktopAudioConfigurationTests: XCTestCase {
    func testConfigurationChangeTargetsCurrentEngineAndBoundsRapidRestarts() async throws {
        let center = NotificationCenter()
        let engine = NSObject()
        let currentID = ObjectIdentifier(engine)
        let running = OSAllocatedUnfairLock(initialState: true)
        var starts: [Bool] = []
        var restarts = 0
        var recovered = 0
        var interruptions: [Bool] = []
        let pipeline = DesktopVoiceAudioPipeline(
            notificationCenter: center,
            configChangeDebounceDelay: .milliseconds(10),
            configChangeBackoffDelay: .milliseconds(15),
            activateAndStartOverride: { useVP in
                starts.append(useVP)
                running.withLock { $0 = true }
            },
            inPlaceRestartOverride: {
                restarts += 1
                running.withLock { $0 = true }
                return true
            },
            engineRunningOverride: { running.withLock { $0 } },
            activeEngineIDOverride: { currentID },
            hasVoiceProcessingOverride: { true }
        )
        pipeline.onEngineRecovered = { recovered += 1 }
        pipeline.onSessionInterrupted = { interruptions.append($0) }
        try await pipeline.start()
        defer { pipeline.stop() }
        center.post(name: .AVAudioEngineConfigurationChange, object: engine)
        try await Task.sleep(for: .milliseconds(60))
        running.withLock { $0 = false }
        center.post(name: .AVAudioEngineConfigurationChange, object: NSObject())
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(restarts, 0)

        for expected in 1...6 {
            running.withLock { $0 = false }
            center.post(name: .AVAudioEngineConfigurationChange, object: engine)
            for _ in 0..<100 where recovered < expected {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertEqual(recovered, expected)
            if expected == 2 {
                XCTAssertEqual(starts, [true])
                XCTAssertEqual(restarts, 2)
            }
        }
        XCTAssertEqual(starts, [true, false])
        XCTAssertTrue(pipeline.isVoiceProcessingDisabledForSession)
        XCTAssertEqual(restarts, 5)
        running.withLock { $0 = false }
        center.post(name: .AVAudioEngineConfigurationChange, object: engine)
        for _ in 0..<100 where interruptions.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(interruptions, [true, false])
        XCTAssertEqual(restarts, 5)

        // A queued notification from the previous call must not restart the next one.
        center.post(name: .AVAudioEngineConfigurationChange, object: engine)
        pipeline.stop()
        try await pipeline.start()
        running.withLock { $0 = false }
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(restarts, 5)
        XCTAssertEqual(starts, [true, false, true])
    }

    func testCallResumesRecognitionThenOffersRetryWhenRecoveryIsExhausted() async {
        let settings = DesktopSettings(defaults: UserDefaults(suiteName: "amber.audio.\(UUID())")!,
            credentials: DesktopMemoryCredentials(), voiceSecrets: DesktopMemoryVoiceSecretStore())
        settings.voiceSettings.asrMode = .onDevicePreferred
        let owner = DesktopConversation(title: "Audio")
        let workspace = DesktopWorkspace(settings: settings, storage: DesktopMemoryConversationStorage([owner]),
            provider: DesktopVoiceAndRealtimeTests.StubTextProvider(), initialConversations: [owner])
        let audio = DesktopVoiceAndRealtimeTests.StubAudioPipeline()
        let asr = DesktopVoiceAndRealtimeTests.StubASRService()
        let session = DesktopVoiceCallSession(
            permissionChecker: DesktopVoiceAndRealtimeTests.StubPermissionChecker(granted: true, message: nil, needsSettings: false),
            audioPipeline: audio, asrFactory: { _ in asr },
            transportFactory: { DesktopVoiceAndRealtimeTests.StubCascadedTransport() }
        )
        await session.startCall(workspace: workspace)
        defer { session.endCall() }
        XCTAssertTrue(asr.isListening)
        asr.stopListening()
        audio.onEngineRecovered?()
        XCTAssertTrue(asr.isListening)
        session.toggleMute()
        audio.onEngineRecovered?()
        XCTAssertFalse(asr.isListening)
        audio.onSessionInterrupted?(true)
        audio.onSessionInterrupted?(false)
        XCTAssertEqual(session.phase, .failed)
        XCTAssertTrue(session.keepsCallSurfaceVisible)
        XCTAssertTrue(session.errorMessage?.contains("重试") == true)
        XCTAssertFalse(audio.started)
        await session.retryLastCall()
        XCTAssertTrue(audio.started)
        XCTAssertEqual(session.phase, .listening)
    }
}
