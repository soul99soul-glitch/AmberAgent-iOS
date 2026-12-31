import AVFoundation
import Foundation

enum QwenAudio4ASRWireProtocol {
    enum Failure: Error, Equatable {
        case missingKey, invalidKey, unsupported, busy, network

        var notice: String {
            switch self {
            case .missingKey: "未配置百炼 API Key，已改用系统语音识别"
            case .invalidKey: "百炼语音识别密钥无效，已临时切回系统识别"
            case .unsupported: "当前百炼配置暂不支持 Qwen-Audio-4-ASR，已切回系统识别"
            case .busy: "百炼语音识别繁忙，已临时切回系统识别"
            case .network: "网络不稳定，已临时切回系统识别"
            }
        }

        var retryLimit: Int { self == .network ? 2 : self == .busy ? 1 : 0 }

        // Never propagate provider messages (which can echo credentials) to UI or logs.
        static func classify(status: Int? = nil, detail: String) -> Self {
            let text = detail.lowercased()
            if status == 401 || status == 403 || ["invalidapikey", "unauthorized", "http 401", "http 403"].contains(where: text.contains) {
                return .invalidKey
            }
            if status == 400 || status == 404 || ["workspace", "invalidmodel", "unsupported", "http 400", "http 404"].contains(where: text.contains) {
                return .unsupported
            }
            if status == 429 || ["throttling", "ratelimit", "http 429"].contains(where: text.contains) { return .busy }
            return .network
        }
    }

    struct Endpoint {
        let url: URL
        let headers: [String: String]
    }

    static func endpoint(_ config: IOSGeminiLiveConfiguration?, options: DashScopeVoiceOptions) -> Result<Endpoint, Failure> {
        guard let config, !config.apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return .failure(.missingKey) }
        let workspace = options.workspaceID ?? ""
        guard [config.baseUrl, config.apiKey, workspace].allSatisfy({ $0.rangeOfCharacter(from: .controlCharacters) == nil }),
              workspace.isEmpty || (workspace == workspace.trimmingCharacters(in: .whitespaces) && DashScopeRealtimeWire.workspaceHost(options) != nil),
              var parts = DashScopeRealtimeWire.socketComponents(base: config.baseUrl, options: options, inference: true)
        else { return .failure(.unsupported) }
        parts.path = "/api-ws/v1/inference"
        parts.query = nil
        parts.fragment = nil
        guard let url = parts.url else { return .failure(.unsupported) }
        var headers = ["Authorization": "Bearer " + config.apiKey.trimmingCharacters(in: .whitespaces)]
        if !workspace.isEmpty { headers["X-DashScope-WorkSpace"] = workspace }
        return .success(Endpoint(url: url, headers: headers))
    }

    static func credentialHint(_ config: IOSGeminiLiveConfiguration?, options: DashScopeVoiceOptions) -> String {
        switch endpoint(config, options: options) {
        case .success: "复用百炼实时语音凭据"
        case .failure(.missingKey): "未配置百炼 API Key，通话将使用系统识别"
        case .failure: "百炼接口配置无效，通话将使用系统识别"
        }
    }

    static func frame(taskID: String, finish: Bool = false) -> [String: Any] {
        let header = ["action": finish ? "finish-task" : "run-task", "task_id": taskID, "streaming": "duplex"]
        var payload: [String: Any] = ["input": [String: String]()]
        if !finish {
            payload["task_group"] = "audio"
            payload["task"] = "asr"
            payload["function"] = "recognition"
            payload["model"] = "qwen-audio-4-asr-streaming"
            payload["parameters"] = ["format": "pcm", "sample_rate": 16000, "intermediate_result_enabled": true] as [String: Any]
        }
        return ["header": header, "payload": payload]
    }

    enum Event: Equatable {
        case started, finished, failed(Failure)
        case transcript(String, final: Bool, beginTime: Int?)
    }

    static func parse(_ data: Data, taskID: String) -> Event? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let header = root["header"] as? [String: Any],
              (header["task_id"] as? String ?? taskID) == taskID else { return nil }
        switch header["event"] as? String ?? header["action"] as? String {
        case "task-started": return .started
        case "task-finished": return .finished
        case "task-failed":
            let code = header["error_code"] as? String ?? ""
            let message = header["error_message"] as? String ?? ""
            return .failed(.classify(status: Int(code) ?? header["error_code"] as? Int, detail: code + " " + message))
        case "result-generated":
            guard let payload = root["payload"] as? [String: Any], let output = payload["output"] as? [String: Any] else { return nil }
            let sentence = output["sentence"] as? [String: Any] ?? [:]
            guard sentence["heartbeat"] as? Bool != true,
                  let text = [sentence["text"], output["text"]].compactMap({ ($0 as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) })
                    .first(where: { !$0.isEmpty }) else { return nil }
            return .transcript(text, final: sentence["sentence_end"] as? Bool == true, beginTime: sentence["begin_time"] as? Int)
        default: return nil
        }
    }
}

/// A socket owns exactly one task. Stopping detaches its consumer while it waits for the finish acknowledgement.
@MainActor
private final class QwenASRTask {
    typealias Wire = QwenAudio4ASRWireProtocol
    private let id = UUID().uuidString.lowercased()
    private let socket: any BinaryVoiceWebSocket
    private(set) var ready = false
    private var closed = false
    private var finishing = false
    private var sentFinish = false
    private var writer: Task<Void, Never>?
    private var timeout: Task<Void, Never>?
    private(set) var pending: [Data] = []
    var onEvent: ((Wire.Event) -> Void)?

    init(socket: any BinaryVoiceWebSocket) {
        self.socket = socket
    }

    func start(_ endpoint: Wire.Endpoint) {
        socket.onMessage = { [weak self] data in
            guard let self, !self.closed, let event = Wire.parse(data, taskID: self.id) else { return }
            switch event {
            case .started:
                self.ready = true
                if !self.finishing { self.timeout?.cancel() }
                self.flush()
            case .finished, .failed:
                self.close(event)
            case .transcript:
                if self.ready { self.onEvent?(event) }
            }
        }
        socket.onClosed = { [weak self] detail, _ in self?.fail(detail) }
        expire(after: .seconds(10))
        Task {
            do {
                try await socket.connect(url: endpoint.url, headers: endpoint.headers)
                guard !closed else { return }
                try await socket.send(jsonObject: Wire.frame(taskID: id))
            } catch { fail(error.localizedDescription) }
        }
    }

    func append(_ chunks: [Data]) {
        guard !closed, !finishing, !chunks.isEmpty else { return }
        pending += chunks
        // 25 x 100 ms, also bounds the queue if the network stalls after setup.
        if pending.count > 25 { pending.removeFirst(pending.count - 25) }
        flush()
    }

    func finish(timeout: Duration, discard: Bool = false) {
        if discard {
            onEvent = nil
            pending.removeAll()
        }
        guard !closed, !finishing else { return }
        finishing = true
        expire(after: timeout)
        flush()
    }

    private func flush() {
        guard ready, !closed, writer == nil, !sentFinish else { return }
        writer = Task {
            defer { writer = nil }
            do {
                while !closed, !pending.isEmpty {
                    let chunk = pending.removeFirst()
                    try await socket.send(binary: chunk)
                }
                if !closed, finishing {
                    sentFinish = true
                    try await socket.send(jsonObject: Wire.frame(taskID: id, finish: true))
                }
            } catch { fail(error.localizedDescription) }
        }
    }

    private func expire(after delay: Duration) {
        timeout?.cancel()
        // Retain even a detached task until its acknowledgement or deadline.
        timeout = Task {
            do { try await Task.sleep(for: delay) } catch { return }
            // Only a missing finish acknowledgement can be treated as a normal end.
            close(sentFinish ? .finished : .failed(.network))
        }
    }

    private func fail(_ detail: String) {
        close(.failed(.classify(status: socket.upgradeStatus, detail: detail)))
    }

    private func close(_ event: Wire.Event) {
        guard !closed else { return }
        closed = true
        timeout?.cancel()
        writer?.cancel()
        socket.onMessage = nil
        socket.onClosed = nil
        socket.close()
        onEvent?(event)
        onEvent = nil
    }
}

@MainActor
final class QwenAudio4StreamingASRService: VoiceASRServiceProtocol {
    typealias Wire = QwenAudio4ASRWireProtocol
    var onPartialTranscript: ((String) -> Void)?
    var onFinalTranscript: ((String) -> Void)?
    var onError: ((String) -> Void)?
    var onFallbackToSystemRequested: ((String) -> Void)?
    var usesPreRollBargeIn: Bool { true }

    private let endpoint: Wire.Endpoint
    private let webSocketFactory: @MainActor () -> any BinaryVoiceWebSocket
    private let finishTimeout: Duration
    private let retryDelay: Duration
    private var stream: QwenASRTask?
    private var retry: Task<Void, Never>?
    private var retries = 0
    private var silence: Task<Void, Never>?
    private var chunker = GeminiTranscribePCM16kChunker()
    private var preRoll = PCM16kRingBuffer(maxBytes: GeminiTranscribeLiveASRService.bargeInPreRollMaxBytes)
    private var listening = false
    private var committing = false
    private var stopped = false
    private var pushToTalk = false
    private var agentSpeaking = false
    private var allowBargeIn = false
    private var speechActive = false
    private var silenceFloor: TimeInterval = 0
    private var confirmed = ""
    private var interim = ""
    private var lastFinal: (text: String, beginTime: Int?)?
    private var transcript: String { Self.joinTranscript(confirmed, interim) }

    init(endpoint: Wire.Endpoint, finishTimeout: Duration = .milliseconds(1500), retryDelay: Duration = .seconds(1),
         webSocketFactory: @escaping @MainActor () -> any BinaryVoiceWebSocket = { URLSessionGeminiLiveWebSocketClient() }) {
        self.endpoint = endpoint
        self.finishTimeout = finishTimeout
        self.retryDelay = retryDelay
        self.webSocketFactory = webSocketFactory
    }

    func startListening(languageCode _: String) {
        guard !stopped else { return }
        stopListening()
        listening = true
        if !agentSpeaking { connect() }
    }

    private func connect(buffered: [Data] = []) {
        let next = QwenASRTask(socket: webSocketFactory())
        stream = next
        next.onEvent = { [weak self, weak next] event in
            guard let self, let next, self.stream === next else { return }
            switch event {
            case .started: break
            case .transcript(let text, let final, let beginTime):
                self.receive(text, final: final, beginTime: beginTime)
            case .finished:
                self.stream = nil
                if self.committing { self.complete() }
                else { self.recover(.network, from: next) }
            case .failed(let failure):
                self.stream = nil
                self.recover(failure, from: next)
            }
        }
        next.append(buffered)
        if retries == 0 {
            next.start(endpoint)
        } else {
            retry = Task { [weak self] in
                guard let delay = self?.retryDelay else { return }
                do { try await Task.sleep(for: delay) } catch { return }
                guard let self, self.stream === next else { return }
                self.retry = nil
                next.start(self.endpoint)
                if self.committing { next.finish(timeout: self.finishTimeout) }
            }
        }
    }

    private func recover(_ failure: Wire.Failure, from previous: QwenASRTask) {
        // A release before task-started can be retried without replaying any sent audio.
        if retries < failure.retryLimit && (!committing || !previous.ready) {
            retries += 1
            lastFinal = nil
            if !interim.isEmpty {
                confirmed = transcript
                interim = ""
            }
            connect(buffered: previous.pending)
            return
        }
        let text = transcript
        let shouldSubmit = committing && !text.isEmpty
        teardown()
        if shouldSubmit { onFinalTranscript?(text) }
        onFallbackToSystemRequested?(failure.notice)
    }

    func appendAudioBuffer(_ buffer: AVAudioPCMBuffer) {
        guard listening, !committing else { return }
        if agentSpeaking {
            if allowBargeIn { preRoll.append(chunker.convertToPCM16k(buffer)) }
        } else {
            stream?.append(chunker.append(buffer))
        }
    }

    func setAgentSpeaking(_ speaking: Bool, allowAutoBargeIn: Bool) {
        allowBargeIn = allowAutoBargeIn
        if !allowBargeIn { preRoll.clear() }
        guard speaking != agentSpeaking else { return }
        agentSpeaking = speaking
        guard listening else { return }
        if speaking {
            stopListening()
            listening = true
        } else {
            preRoll.clear()
            chunker.reset()
            connect()
        }
    }

    func notifyBargeInDetected() {
        guard listening, agentSpeaking, allowBargeIn else { return }
        agentSpeaking = false
        speechActive = true
        connect(buffered: preRoll.drainChunks())
    }

    func setPushToTalkMode(_ enabled: Bool) {
        pushToTalk = enabled
        if enabled { silence?.cancel() }
    }

    func setEndpointSilenceFloor(_ seconds: TimeInterval) {
        silenceFloor = max(0, seconds)
    }

    func notifySpeechActivity(_ isSpeaking: Bool) {
        guard listening, !committing, !agentSpeaking, speechActive != isSpeaking else { return }
        speechActive = isSpeaking
        scheduleCommit()
    }

    private func receive(_ text: String, final: Bool, beginTime: Int?) {
        if final {
            if let lastFinal, lastFinal.text == text, lastFinal.beginTime == beginTime,
               beginTime != nil || interim.isEmpty { return }
            lastFinal = (text, beginTime)
            confirmed = Self.joinTranscript(confirmed, text)
            interim = ""
        } else {
            interim = text
        }
        onPartialTranscript?(transcript)
        scheduleCommit()
    }

    private func scheduleCommit() {
        silence?.cancel()
        guard listening, !speechActive, !pushToTalk, !committing, !transcript.isEmpty else { return }
        let base = interim.isEmpty ? 0.55 : VoiceSemanticEndpointingPolicy.recommendedSilenceDuration(forPartialTranscript: transcript)
        let delay = VoiceSemanticEndpointingPolicy.effectiveSilenceDuration(baseSeconds: base, patienceFloorSeconds: silenceFloor)
        silence = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            self?.commitNow()
        }
    }

    func commitNow() {
        guard listening, !committing, let stream else { return }
        committing = true
        silence?.cancel()
        if let tail = chunker.flushRemaining() { stream.append([tail]) }
        if retry != nil {
            retry?.cancel()
            retry = nil
            stream.start(endpoint)
        }
        stream.finish(timeout: finishTimeout)
    }

    private func complete() {
        let text = transcript
        stopListening()
        if text.isEmpty { onError?("未识别到清晰语音，请再说一次。") }
        else { onFinalTranscript?(text) }
    }

    func stopListening() {
        silence?.cancel()
        if retry == nil { stream?.finish(timeout: finishTimeout, discard: true) }
        retry?.cancel()
        retry = nil
        stream = nil
        retries = 0
        listening = false
        committing = false
        speechActive = false
        confirmed = ""
        interim = ""
        lastFinal = nil
        chunker.reset()
        preRoll.clear()
    }

    func teardown() {
        stopped = true
        stopListening()
    }
}
