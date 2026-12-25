import AVFoundation
import XCTest
@testable import iosApp

@MainActor
final class IOSVoiceASRTests: XCTestCase {
    private func audio(frames: AVAudioFrameCount) throws -> AVAudioPCMBuffer {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        buffer.frameLength = frames
        let samples = try XCTUnwrap(buffer.floatChannelData?[0])
        for index in 0..<Int(frames) { samples[index] = 0.5 }
        return buffer
    }

    func testRingSilentTailPreservesFinalButNeverCommitsPartialOrOtherErrors() throws {
        for (partial, code) in [("", 1110), ("未定稿", 1110), ("", 203)] {
            let service = AppleStreamingASRService()
            var emit: ((String, Bool) -> Void)?
            var finals: [String] = []
            var errors = 0
            service.recognizeForTesting = { emit = $0 }
            service.onFinalTranscript = { finals.append($0) }
            service.onError = { _ in errors += 1 }
            service.requiresFinalResult = true
            service.setPushToTalkMode(true)
            service.startListening(languageCode: "zh-CN")
            emit?("已定稿", true)
            service.appendAudioBuffer(try audio(frames: 32))
            if !partial.isEmpty { emit?(partial, false) }
            service.commitNow()
            XCTAssertTrue(finals.isEmpty)
            service.receiveRecognitionError(NSError(domain: "kAFAssistantErrorDomain", code: code))
            let acceptsTail = partial.isEmpty && code == 1110
            XCTAssertEqual(finals, acceptsTail ? ["已定稿"] : [])
            XCTAssertEqual(errors, acceptsTail ? 0 : 1)
        }
    }

    func testHeldRingResumesAfterSilentSegmentWithoutSubmittingEarly() throws {
        let service = AppleStreamingASRService()
        var segments: [(String, Bool) -> Void] = []
        var finals: [String] = []
        service.recognizeForTesting = { segments.append($0) }
        service.onFinalTranscript = { finals.append($0) }
        service.onError = { XCTFail($0) }
        service.requiresFinalResult = true
        service.setPushToTalkMode(true)
        service.startListening(languageCode: "zh-CN")
        let first = try XCTUnwrap(segments.first)
        first("上半句", true)
        service.appendAudioBuffer(try audio(frames: 440))
        let silent = try XCTUnwrap(segments.last)
        service.receiveRecognitionError(NSError(domain: "kAFAssistantErrorDomain", code: 1110))
        service.appendAudioBuffer(try audio(frames: 440))
        XCTAssertEqual(segments.count, 3)
        silent("迟到", true)
        XCTAssertTrue(finals.isEmpty)
        service.commitNow()
        let last = try XCTUnwrap(segments.last)
        last("下半句", true)
        XCTAssertEqual(finals, ["上半句下半句"])
    }

    func testApplePushToTalkAccumulatesSystemFinalsAndWaitsForExplicitCommit() async throws {
        let service = AppleStreamingASRService()
        var segments: [(String, Bool) -> Void] = []
        service.recognizeForTesting = { segments.append($0) }
        var partials: [String] = []
        var finals: [String] = []
        service.onPartialTranscript = { partials.append($0) }
        service.onFinalTranscript = { finals.append($0) }
        service.setPushToTalkMode(true)
        service.startListening(languageCode: "zh-CN")
        let first = try XCTUnwrap(segments.first)
        service.notifySpeechActivity(true)
        first("第一", false)
        service.notifySpeechActivity(false)
        try await Task.sleep(for: .seconds(1))
        XCTAssertTrue(finals.isEmpty)
        first("第一句", true)
        service.appendAudioBuffer(try audio(frames: 1_600))
        XCTAssertEqual(segments.count, 2)
        first("迟到的旧片段", true)
        let second = try XCTUnwrap(segments.last)
        second("第二", false)
        second("第二句", true)
        XCTAssertEqual(partials.last, "第一句第二句")
        XCTAssertTrue(finals.isEmpty)
        service.commitNow()
        service.commitNow()
        XCTAssertEqual(finals, ["第一句第二句"])

        // Release while the new segment has audio but no partial result yet.
        service.startListening(languageCode: "en-US")
        segments.last?("first", true)
        service.appendAudioBuffer(try audio(frames: 1_600))
        service.commitNow()
        XCTAssertEqual(finals.count, 1)
        segments.last?("second", true)
        XCTAssertEqual(finals.last, "first second")

        service.setPushToTalkMode(false)
        service.startListening(languageCode: "zh-CN")
        segments.last?("免提", true)
        XCTAssertEqual(finals, ["第一句第二句", "first second", "免提"])
    }

    func testWhisperPushToTalkWaitsAcrossSilenceAndDurationBoundaryThenUploadsOnce() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [WhisperTestProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        var uploads = 0
        let service = CloudWhisperASRService(configProvider: {
            uploads += 1
            return ("https://whisper.example/v1", "test-key", "whisper-1")
        }, urlSession: session)
        var finals: [String] = []
        let committed = expectation(description: "explicit commit")
        let automatic = expectation(description: "hands-free endpoint")
        service.onFinalTranscript = { text in
            finals.append(text)
            if finals.count == 1 { committed.fulfill() } else { automatic.fulfill() }
        }
        service.onError = { XCTFail($0) }
        let segment = try audio(frames: 16_000)
        service.setPushToTalkMode(true)
        service.startListening(languageCode: "zh-CN")
        service.notifySpeechActivity(true)
        service.appendAudioBuffer(segment)
        service.notifySpeechActivity(false)
        try await Task.sleep(for: .seconds(1))
        XCTAssertEqual(uploads, 0)
        service.notifySpeechActivity(true)
        for _ in 0..<30 { service.appendAudioBuffer(segment) }
        XCTAssertEqual(uploads, 0)
        service.commitNow()
        service.commitNow()
        await fulfillment(of: [committed], timeout: 3)
        XCTAssertEqual(uploads, 1)
        XCTAssertEqual(finals, ["完整语音"])

        service.setPushToTalkMode(false)
        service.startListening(languageCode: "zh-CN")
        service.notifySpeechActivity(true)
        service.appendAudioBuffer(segment)
        service.notifySpeechActivity(false)
        await fulfillment(of: [automatic], timeout: 3)
        XCTAssertEqual(uploads, 2)
    }

    func testAppleStreamingASRRespectsEndpointSilenceFloorAcrossPartialAndEarlySystemFinal() async throws {
        let service = AppleStreamingASRService()
        var segments: [(String, Bool) -> Void] = []
        service.recognizeForTesting = { segments.append($0) }
        var finals: [String] = []
        service.onFinalTranscript = { finals.append($0) }

        service.setEndpointSilenceFloor(1.8)
        service.startListening(languageCode: "zh-CN")
        let first = try XCTUnwrap(segments.first)
        service.notifySpeechActivity(true)
        first("其实我刚才", false)
        service.notifySpeechActivity(false)

        // Wait past default regularSilenceSeconds (1.05s): must NOT commit yet under 1.8s patience floor.
        try await Task.sleep(for: .milliseconds(1_250))
        XCTAssertTrue(finals.isEmpty)

        // Early system final also waits for patience floor and merges subsequent continuation segment.
        first("其实我刚才", true)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertTrue(finals.isEmpty)

        service.notifySpeechActivity(true)
        service.appendAudioBuffer(try audio(frames: 1_600))
        let second = try XCTUnwrap(segments.last)
        second("还想补一句", false)
        service.notifySpeechActivity(false)

        try await Task.sleep(for: .milliseconds(1_200))
        XCTAssertTrue(finals.isEmpty)

        for _ in 0..<40 where finals.isEmpty {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(finals, ["其实我刚才还想补一句"])
    }

    func testAppleEarlyFinalSurvivesSilentAudioAndCommitsOnlyOnce() async throws {
        let service = AppleStreamingASRService()
        var segments: [(String, Bool) -> Void] = []
        service.recognizeForTesting = { segments.append($0) }
        var finals: [String] = []
        service.onFinalTranscript = { finals.append($0) }
        service.setEndpointSilenceFloor(1.2)
        service.startListening(languageCode: "zh-CN")
        let first = try XCTUnwrap(segments.first)
        service.notifySpeechActivity(true)
        first("到这里", false)
        first("到这里就好了", true)
        service.notifySpeechActivity(false)
        let silence = try audio(frames: 1_600)
        silence.floatChannelData?[0].update(repeating: 0, count: Int(silence.frameLength))
        service.appendAudioBuffer(silence)
        first("迟到的旧结果", true)
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertTrue(finals.isEmpty)
        try await Task.sleep(for: .milliseconds(850))
        segments.last?("迟到的新结果", true)
        XCTAssertEqual(finals, ["到这里就好了"])
    }

    func testAppleEarlyFinalReschedulesTimerAfterPushToTalkToggle() async throws {
        let service = AppleStreamingASRService()
        var segments: [(String, Bool) -> Void] = []
        service.recognizeForTesting = { segments.append($0) }
        var finals: [String] = []
        service.onFinalTranscript = { finals.append($0) }
        service.setEndpointSilenceFloor(0.15)
        service.startListening(languageCode: "zh-CN")
        let first = try XCTUnwrap(segments.first)
        service.notifySpeechActivity(true)
        first("先听我说", false)
        service.notifySpeechActivity(false)
        service.setPushToTalkMode(true)
        service.setPushToTalkMode(false)
        first("先听我说完", true)
        for _ in 0..<80 where finals.isEmpty {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(finals, ["先听我说完"])
    }

    func testCloudWhisperASRRespectsEndpointSilenceFloor() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [WhisperTestProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        var uploads = 0
        let service = CloudWhisperASRService(configProvider: {
            uploads += 1
            return ("https://whisper.example/v1", "test-key", "whisper-1")
        }, urlSession: session)
        let committed = expectation(description: "patience floor whisper commit")
        service.onFinalTranscript = { _ in committed.fulfill() }
        service.onError = { XCTFail($0) }

        let segment = try audio(frames: 16_000)
        service.setEndpointSilenceFloor(1.8)
        service.startListening(languageCode: "zh-CN")
        service.notifySpeechActivity(true)
        service.appendAudioBuffer(segment)
        service.notifySpeechActivity(false)

        // Past default 1.05s silence window: must still wait for 1.8s patience floor.
        try await Task.sleep(for: .milliseconds(1_250))
        XCTAssertEqual(uploads, 0)

        await fulfillment(of: [committed], timeout: 3)
        XCTAssertEqual(uploads, 1)
    }
}

private final class WhisperTestProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil,
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(#"{"text":"完整语音"}"#.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
