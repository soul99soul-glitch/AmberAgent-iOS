import XCTest
import AVFoundation
@testable import iosApp

final class IOSTTSPlayerTests: XCTestCase {
    @MainActor
    func testStaleUtteranceCallbackDoesNotStopCurrentSpeech() async {
        let player = IOSTTSPlayer()
        defer { player.stop() }

        player.speak(text: "旧试听文本")
        player.speak(text: "新试听文本")
        player.speechSynthesizer(
            AVSpeechSynthesizer(),
            didCancel: AVSpeechUtterance(string: "已结束的旧试听文本")
        )

        await Task.yield()
        await Task.yield()

        XCTAssertTrue(player.isSpeaking)
    }

    @MainActor
    func testRingPressCancelsSpeechWaitingForAudioActivation() async throws {
        let player = IOSTTSPlayer()
        let ring = IdeaRingDictation()
        ring.linkReady = { true }
        ring.attach(.init(owner: UUID(), read: { .init(conversation: "chat", text: "") }, apply: { _, _ in }))
        defer { ring.cancel(); player.stop() }
        player.speak(text: "测试", profile: .systemDefault(), apiKey: nil, baseUrl: "")
        XCTAssertTrue(player.isSpeaking)
        XCTAssertEqual(player.levelMeter.outputLevel, 0, "Do not speak before the activation callback")
        ring.receive(.start)
        XCTAssertEqual(ring.phase, .listening)
        XCTAssertFalse(player.isSpeaking)
        await withCheckedContinuation { continuation in
            BackgroundAudioKeepAlive.defaultBlockingAudioWorkRunner({}, { continuation.resume() })
        }
        XCTAssertFalse(player.isSpeaking)
        XCTAssertEqual(player.levelMeter.outputLevel, 0)
        ring.cancel()
        XCTAssertFalse(AppAudioFocus.shared.busy)
    }

    func testResolvedAppLanguageCodeUsesSelectedVoiceLanguage() {
        XCTAssertEqual(
            IOSTTSPlayer.resolvedAppLanguageCode(selectedLanguage: .english),
            "en-US"
        )
        XCTAssertEqual(
            IOSTTSPlayer.resolvedAppLanguageCode(selectedLanguage: .simplifiedChinese),
            "zh-CN"
        )
        XCTAssertEqual(
            IOSTTSPlayer.resolvedAppLanguageCode(selectedLanguage: .traditionalChinese),
            "zh-TW"
        )
        XCTAssertEqual(
            IOSTTSPlayer.resolvedAppLanguageCode(selectedLanguage: .japanese),
            "ja-JP"
        )
        XCTAssertEqual(
            IOSTTSPlayer.resolvedAppLanguageCode(selectedLanguage: .korean),
            "ko-KR"
        )
        XCTAssertEqual(
            IOSTTSPlayer.resolvedAppLanguageCode(selectedLanguage: .russian),
            "ru-RU"
        )
    }

    func testResolvedAppLanguageCodeResolvesSystemSelection() {
        XCTAssertEqual(
            IOSTTSPlayer.resolvedAppLanguageCode(
                selectedLanguage: .system,
                preferredLanguages: ["ja-JP", "en-US"]
            ),
            "ja-JP"
        )
    }
}
