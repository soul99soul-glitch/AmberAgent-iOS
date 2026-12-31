import AVFoundation
import XCTest
#if os(macOS)
@testable import AmberMac
#else
@testable import iosApp
#endif

@MainActor
final class QwenAudio4ASRTests: XCTestCase {
    typealias Wire = QwenAudio4ASRWireProtocol

    private final class Socket: BinaryVoiceWebSocket {
        var onMessage: ((Data) -> Void)?
        var onClosed: ((String, Bool) -> Void)?
        var upgradeStatus: Int?
        var url: URL?
        var headers: [String: String] = [:]
        var frames: [[String: Any]] = []
        var audio: [Data] = []
        var order: [String] = []
        var closed = false

        func connect(url: URL, headers: [String: String]) async throws {
            self.url = url
            self.headers = headers
        }
        func send(jsonObject: [String: Any]) async throws {
            _ = try JSONSerialization.data(withJSONObject: jsonObject)
            frames.append(jsonObject)
            order.append((jsonObject["header"] as? [String: String])?["action"] ?? "?")
        }
        func send(binary: Data) async throws {
            audio.append(binary)
            order.append("pcm")
        }
        func close() { closed = true }

        func emit(_ event: String, output: [String: Any] = [:], fields: [String: Any] = [:]) throws {
            var header = fields
            header["event"] = event
            onMessage?(try JSONSerialization.data(withJSONObject: ["header": header, "payload": ["output": output]]))
        }
        func sentence(_ text: String, final: Bool = false, begin: Int = 0) throws {
            try emit("result-generated", output: ["sentence": ["text": text, "sentence_end": final, "begin_time": begin] as [String: Any]])
        }
    }

    private func config(_ base: String = "") -> IOSGeminiLiveConfiguration {
        .init(providerId: "test", providerName: "test", apiKey: "sk-fixture", baseUrl: base)
    }

    private func pcm(_ value: Int16, frames: AVAudioFrameCount = 1600) throws -> AVAudioPCMBuffer {
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: false))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        buffer.frameLength = frames
        try XCTUnwrap(buffer.int16ChannelData?[0]).update(repeating: value, count: Int(frames))
        return buffer
    }

    private func waitFor(_ predicate: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while !predicate(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(predicate(), file: file, line: line)
    }

    func testSettingsCompatibilityAndMenu() throws {
        let encoded = try JSONEncoder().encode(IOSVoiceASRMode.qwenAudio4ASR)
        XCTAssertEqual(String(decoding: encoded, as: UTF8.self), #""qwen_audio_4_asr""#)
        XCTAssertEqual(try JSONDecoder().decode(IOSVoiceASRMode.self, from: encoded), .qwenAudio4ASR)
        XCTAssertEqual(try JSONDecoder().decode(IOSVoiceASRMode.self, from: Data(#""unknown""#.utf8)), .onDevicePreferred)
        XCTAssertEqual(IOSVoiceASRMode.selectableCases(current: .onDevicePreferred), [.onDevicePreferred, .geminiTranscribeLive, .qwenAudio4ASR])
        XCTAssertEqual(IOSVoiceASRMode.qwenAudio4ASR.title, "Qwen-Audio-4-ASR")
        XCTAssertEqual(IOSVoiceASRMode.qwenAudio4ASR.detail, "百炼流式高精度识别（153 语种）")
        XCTAssertTrue(Wire.credentialHint(nil, options: .init()).contains("系统识别"))
        XCTAssertTrue(Wire.credentialHint(config(), options: .init()).contains("复用百炼"))
    }

    func testWorkspaceRoutingAndUpgradeHeaders() throws {
        var options = DashScopeVoiceOptions(model: DashScopeVoiceOptions.liveModel)
        let shared = try Wire.endpoint(config(), options: options).get()
        XCTAssertEqual(shared.url.absoluteString, "wss://dashscope.aliyuncs.com/api-ws/v1/inference")
        XCTAssertEqual(shared.headers, ["Authorization": "Bearer sk-fixture"])
        options.workspaceID = "ws-7"
        let beijing = try Wire.endpoint(config("https://dashscope-us.aliyuncs.com/v1?q=old#x"), options: options).get()
        XCTAssertEqual(beijing.url.absoluteString, "wss://ws-7.cn-beijing.maas.aliyuncs.com/api-ws/v1/inference")
        XCTAssertEqual(beijing.headers["X-DashScope-WorkSpace"], "ws-7")
        options.region = .singapore
        for (base, expected) in [("https://dashscope-intl.aliyuncs.com", "wss://ws-7.ap-southeast-1.maas.aliyuncs.com"),
                                 ("wss://other.cn-beijing.maas.aliyuncs.com", "wss://other.cn-beijing.maas.aliyuncs.com"),
                                 ("http://relay.test:8080/old?query#frag", "ws://relay.test:8080"),
                                 ("ws://relay.test", "ws://relay.test")] {
            XCTAssertEqual(try Wire.endpoint(config(base), options: options).get().url.absoluteString, expected + "/api-ws/v1/inference")
        }
        for invalid in ["file:///tmp", "https://user:pass@relay.test", "https://bad\n.test", "wss://"] {
            XCTAssertThrowsError(try Wire.endpoint(config(invalid), options: options).get())
        }
        for invalid in ["-ws", "ws-", "bad.id", "a\rb", String(repeating: "x", count: 64)] {
            options.workspaceID = invalid
            XCTAssertThrowsError(try Wire.endpoint(config(), options: options).get())
        }
        XCTAssertThrowsError(try Wire.endpoint(nil, options: options).get()) { XCTAssertEqual($0 as? Wire.Failure, .missingKey) }
    }

    func testReleaseBeforeStartedBoundsPCMThenFlushesAndFinishes() async throws {
        let socket = Socket()
        let endpoint = try Wire.endpoint(config(), options: .init()).get()
        let service = QwenAudio4StreamingASRService(endpoint: endpoint) { socket }
        service.setPushToTalkMode(true)
        service.startListening(languageCode: "zh")
        for value in 1...27 { service.appendAudioBuffer(try pcm(Int16(value))) }
        service.commitNow()
        service.commitNow()
        try await waitFor { !socket.frames.isEmpty }
        XCTAssertEqual(socket.url, endpoint.url)
        XCTAssertEqual(socket.headers, endpoint.headers)
        XCTAssertEqual(socket.order, ["run-task"])
        let frame = try XCTUnwrap(socket.frames.first)
        let header = try XCTUnwrap(frame["header"] as? [String: String])
        let id = try XCTUnwrap(header["task_id"])
        XCTAssertEqual(UUID(uuidString: id)?.uuidString.lowercased(), id)
        XCTAssertEqual(header["streaming"], "duplex")
        let payload = try XCTUnwrap(frame["payload"] as? [String: Any])
        XCTAssertEqual(payload["model"] as? String, "qwen-audio-4-asr-streaming")
        XCTAssertEqual(payload["task_group"] as? String, "audio")
        XCTAssertEqual(payload["task"] as? String, "asr")
        XCTAssertEqual(payload["function"] as? String, "recognition")
        let parameters = try XCTUnwrap(payload["parameters"] as? [String: Any])
        XCTAssertEqual(parameters.count, 3)
        XCTAssertEqual(parameters["format"] as? String, "pcm")
        XCTAssertEqual(parameters["sample_rate"] as? Int, 16000)
        XCTAssertEqual(parameters["intermediate_result_enabled"] as? Bool, true)
        try socket.emit("task-started", fields: ["task_id": "stale"])
        XCTAssertTrue(socket.audio.isEmpty)
        socket.onMessage?(Data(#"{"header":{"action":"task-started"}}"#.utf8))
        try await waitFor { socket.order.last == "finish-task" }
        XCTAssertEqual(socket.order, ["run-task"] + Array(repeating: "pcm", count: 25) + ["finish-task"])
        XCTAssertEqual(socket.audio.map { Int($0.first ?? 0) }, Array(3...27))
        XCTAssertTrue(socket.audio.allSatisfy { $0.count == 3200 && $0[$0.startIndex + 1] == 0 })
        let finish = try XCTUnwrap(socket.frames.last)
        XCTAssertEqual(finish["header"] as? [String: String], ["task_id": id, "action": "finish-task", "streaming": "duplex"])
        XCTAssertEqual((finish["payload"] as? [String: Any])?.count, 1)
        XCTAssertFalse(socket.closed)
        try socket.emit("task-finished")
        XCTAssertTrue(socket.closed)
    }

    func testSentenceHeartbeatDeduplicationAndNextTurnTimeout() async throws {
        var sockets: [Socket] = []
        var finals: [String] = [], partials: [String] = []
        let service = QwenAudio4StreamingASRService(endpoint: try Wire.endpoint(config(), options: .init()).get(),
                                                    finishTimeout: .milliseconds(100)) {
            let socket = Socket()
            sockets.append(socket)
            return socket
        }
        service.onPartialTranscript = { partials.append($0) }
        service.onFinalTranscript = { finals.append($0) }
        service.setPushToTalkMode(true)
        service.startListening(languageCode: "zh")
        let first = try XCTUnwrap(sockets.first)
        try await waitFor { !first.frames.isEmpty }
        try first.emit("task-started")
        try first.emit("result-generated", output: ["sentence": ["heartbeat": true], "text": "忽略"])
        try first.sentence("  ")
        try first.sentence(" 早 ")
        try first.sentence("早安", final: true)
        try first.sentence("早安", final: true)
        try first.emit("result-generated", output: ["text": "你好"])
        XCTAssertEqual(partials, ["早", "早安", "早安你好"])
        XCTAssertTrue(finals.isEmpty)
        service.commitNow()
        try await waitFor { first.order.last == "finish-task" }
        let late = first.onMessage
        try first.sentence("你好呀", final: true, begin: 1200)
        try first.emit("task-finished")
        XCTAssertEqual(finals, ["早安你好呀"])
        service.startListening(languageCode: "zh")
        let second = try XCTUnwrap(sockets.last)
        try await waitFor { !second.frames.isEmpty }
        XCTAssertNotEqual((first.frames.first?["header"] as? [String: String])?["task_id"],
                          (second.frames.first?["header"] as? [String: String])?["task_id"])
        late?(Data(#"{"header":{"event":"task-finished"}}"#.utf8))
        try second.emit("task-started")
        try second.sentence("再见")
        service.commitNow()
        try await waitFor { second.closed }
        XCTAssertEqual(finals, ["早安你好呀", "再见"])
    }

    func testHandsFreeWaitsForLocalSpeechEndAndFinishesOnce() async throws {
        let socket = Socket()
        let service = QwenAudio4StreamingASRService(endpoint: try Wire.endpoint(config(), options: .init()).get()) { socket }
        var finals: [String] = []
        service.onFinalTranscript = { finals.append($0) }
        service.startListening(languageCode: "zh")
        try await waitFor { !socket.frames.isEmpty }
        try socket.emit("task-started")
        service.notifySpeechActivity(true)
        try socket.sentence("第一句", final: true)
        try await Task.sleep(for: .milliseconds(620))
        XCTAssertEqual(socket.order, ["run-task"])
        try socket.sentence("第二句", final: true, begin: 1000)
        service.notifySpeechActivity(false)
        try await waitFor { socket.order.last == "finish-task" }
        try socket.emit("task-finished")
        try socket.emit("task-finished")
        XCTAssertEqual(finals, ["第一句第二句"])
    }

    func testPlaybackGatePreRollAndDetachedTeardown() async throws {
        let socket = Socket()
        let service = QwenAudio4StreamingASRService(endpoint: try Wire.endpoint(config(), options: .init()).get()) { socket }
        XCTAssertTrue(service.usesPreRollBargeIn)
        service.onFinalTranscript = { _ in XCTFail("discarded turn") }
        service.setAgentSpeaking(true, allowAutoBargeIn: false)
        service.startListening(languageCode: "zh")
        service.appendAudioBuffer(try pcm(9))
        service.notifyBargeInDetected()
        XCTAssertNil(socket.onMessage)
        service.setAgentSpeaking(true, allowAutoBargeIn: true)
        for value in 1...4 { service.appendAudioBuffer(try pcm(Int16(value))) }
        service.notifyBargeInDetected()
        try await waitFor { !socket.frames.isEmpty }
        try socket.emit("task-started")
        try await waitFor { socket.audio.count == 3 }
        XCTAssertEqual(socket.audio.compactMap { $0.first }, [2, 3, 4])
        try socket.sentence("不提交")
        service.teardown()
        try await waitFor { socket.order.last == "finish-task" }
        try socket.emit("task-finished")
        XCTAssertTrue(socket.closed)
    }

    func testReleasedAudioSurvivesHandshakeTimeoutAndHTTPFailureFallsBack() async throws {
        var sockets: [Socket] = [], notices: [String] = []
        let service = QwenAudio4StreamingASRService(endpoint: try Wire.endpoint(config(), options: .init()).get(),
                                                    finishTimeout: .milliseconds(150), retryDelay: .milliseconds(5)) {
            let socket = Socket()
            sockets.append(socket)
            return socket
        }
        service.onFallbackToSystemRequested = { notices.append($0) }
        service.onError = { _ in XCTFail("A handshake timeout is not silence") }
        service.setPushToTalkMode(true)
        service.startListening(languageCode: "zh")
        service.appendAudioBuffer(try pcm(42, frames: 400))
        service.commitNow()
        try await waitFor { sockets.count == 2 && sockets.last?.order == ["run-task"] }
        let second = try XCTUnwrap(sockets.last)
        XCTAssertTrue(sockets.first?.closed == true)
        try second.emit("task-started")
        try await waitFor { second.order.last == "finish-task" }
        XCTAssertEqual(second.order, ["run-task", "pcm", "finish-task"])
        XCTAssertEqual(second.audio.first?.count, 800)
        XCTAssertEqual(second.audio.first?.first, 42)
        second.upgradeStatus = 403
        second.onClosed?("Bearer sk-fixture", false)
        XCTAssertEqual(notices, [Wire.Failure.invalidKey.notice])
        XCTAssertTrue(second.closed)
    }

    func testFailuresAreClassifiedAndNeverEchoCredentials() async throws {
        for (status, failure) in [(401, Wire.Failure.invalidKey), (403, .invalidKey), (400, .unsupported),
                                  (404, .unsupported), (429, .busy), (503, .network)] {
            XCTAssertEqual(Wire.Failure.classify(status: status, detail: ""), failure)
        }
        for (code, expected) in [("InvalidApiKey", Wire.Failure.invalidKey), ("Unauthorized", .invalidKey),
                                 ("WorkSpace", .unsupported), ("InvalidModel", .unsupported), ("Unsupported", .unsupported),
                                 ("Throttling", .busy), ("RateLimit", .busy), ("Timeout", .network)] {
            var sockets: [Socket] = [], notices: [String] = []
            let service = QwenAudio4StreamingASRService(endpoint: try Wire.endpoint(config(), options: .init()).get(),
                                                        retryDelay: .milliseconds(5)) {
                let socket = Socket()
                sockets.append(socket)
                return socket
            }
            service.onFallbackToSystemRequested = { notices.append($0) }
            service.startListening(languageCode: "zh")
            let attempts = expected == .busy ? 2 : expected == .network ? 3 : 1
            for index in 0..<attempts {
                try await waitFor { sockets.count > index && !sockets[index].frames.isEmpty }
                let socket = try XCTUnwrap(sockets.last)
                try socket.emit("task-started")
                try socket.emit("task-failed", fields: ["error_code": code, "error_message": "Bearer sk-fixture"])
                XCTAssertTrue(socket.closed)
            }
            XCTAssertEqual(sockets.count, attempts)
            XCTAssertEqual(notices, [expected.notice])
            XCTAssertFalse(notices.joined().contains("sk-fixture"))
        }
    }
}
