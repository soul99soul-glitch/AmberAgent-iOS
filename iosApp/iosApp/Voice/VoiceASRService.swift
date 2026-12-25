import AVFoundation
import Foundation
import Speech

/// Pure RIFF/WAVE encoder for uploading VAD-segmented speech to `/v1/audio/transcriptions`.
enum WAVAudioEncoder {
    static func encodeMono16BitPCM(samples: [Int16], sampleRate: Int = 16_000) -> Data {
        let numChannels: UInt16 = 1
        let bitsPerSample: UInt16 = 16
        let byteRate = UInt32(sampleRate) * UInt32(numChannels) * UInt32(bitsPerSample / 8)
        let blockAlign = numChannels * (bitsPerSample / 8)
        let dataSize = UInt32(samples.count * MemoryLayout<Int16>.size)
        let chunkSize = 36 + dataSize

        var data = Data()
        data.reserveCapacity(44 + Int(dataSize))
        data.append(contentsOf: "RIFF".utf8)
        appendLittleEndian(chunkSize, to: &data)
        data.append(contentsOf: "WAVE".utf8)
        data.append(contentsOf: "fmt ".utf8)
        appendLittleEndian(UInt32(16), to: &data)
        appendLittleEndian(UInt16(1), to: &data) // PCM
        appendLittleEndian(numChannels, to: &data)
        appendLittleEndian(UInt32(sampleRate), to: &data)
        appendLittleEndian(byteRate, to: &data)
        appendLittleEndian(blockAlign, to: &data)
        appendLittleEndian(bitsPerSample, to: &data)
        data.append(contentsOf: "data".utf8)
        appendLittleEndian(dataSize, to: &data)
        for sample in samples {
            appendLittleEndian(sample, to: &data)
        }
        return data
    }

    private static func appendLittleEndian<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }
}

/// Unified ASR interface supporting Apple `SFSpeechRecognizer` streaming,
/// Gemini Transcribe Live 1 WebSocket streaming, and Cloud OpenAI-compatible `/v1/audio/transcriptions`.
@MainActor
protocol VoiceASRServiceProtocol: AnyObject {
    var onPartialTranscript: ((String) -> Void)? { get set }
    var onFinalTranscript: ((String) -> Void)? { get set }
    var onError: ((String) -> Void)? { get set }
    var onFallbackToSystemRequested: ((String) -> Void)? { get set }
    var usesPreRollBargeIn: Bool { get }

    func startListening(languageCode: String)
    func appendAudioBuffer(_ buffer: AVAudioPCMBuffer)
    func notifySpeechActivity(_ isSpeaking: Bool)
    func commitNow()
    func stopListening()
    func teardown()
    func setPushToTalkMode(_ enabled: Bool)
    func setAgentSpeaking(_ speaking: Bool, allowAutoBargeIn: Bool)
    func notifyBargeInDetected()
    func setEndpointSilenceFloor(_ seconds: TimeInterval)
}

extension VoiceASRServiceProtocol {
    var onFallbackToSystemRequested: ((String) -> Void)? {
        get { nil }
        set {}
    }

    var usesPreRollBargeIn: Bool { false }

    func teardown() {
        stopListening()
    }

    func setPushToTalkMode(_ enabled: Bool) {}

    func setAgentSpeaking(_ speaking: Bool, allowAutoBargeIn: Bool) {}

    func notifyBargeInDetected() {}

    func setEndpointSilenceFloor(_ seconds: TimeInterval) {}

    static func joinTranscript(_ lhs: String, _ rhs: String) -> String {
        let left = lhs.trimmingCharacters(in: .whitespacesAndNewlines)
        let right = rhs.trimmingCharacters(in: .whitespacesAndNewlines)
        if left.isEmpty { return right }
        if right.isEmpty { return left }
        if let last = left.unicodeScalars.last,
           let first = right.unicodeScalars.first,
           last.isASCII && CharacterSet.alphanumerics.contains(last),
           first.isASCII && CharacterSet.alphanumerics.contains(first) {
            return "\(left) \(right)"
        }
        return left + right
    }
}

// MARK: - Track 1: Apple Native Streaming ASR (On-Device Preferred)

@MainActor
final class AppleStreamingASRService: VoiceASRServiceProtocol {
    var onPartialTranscript: ((String) -> Void)?
    var onFinalTranscript: ((String) -> Void)?
    var onError: ((String) -> Void)?
    var onUnavailable: (() -> Void)?

    // External push-to-talk must drain the recognizer and never submit a partial on error.
    var requiresFinalResult = false

    private var recognizer: SFSpeechRecognizer?
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private var endpointTimer: Task<Void, Never>?
    private var languageCode = ""
    private var isPushToTalk = false
    private var accumulatedFinal = ""
    private var latestPartialText = ""
    private var isListening = false
    private var isSpeechActive = false
    private var didRequestCommit = false
    private var sessionToken = 0
    private var endpointSilenceFloorSeconds: TimeInterval = 0

    #if DEBUG
    var recognizeForTesting: ((@escaping (String, Bool) -> Void) -> Void)?
    #endif

    func setPushToTalkMode(_ enabled: Bool) {
        isPushToTalk = enabled
        if enabled {
            endpointTimer?.cancel()
            endpointTimer = nil
        }
    }

    func setEndpointSilenceFloor(_ seconds: TimeInterval) {
        endpointSilenceFloorSeconds = max(0, seconds)
    }

    func teardown() {
        endpointSilenceFloorSeconds = 0
        stopListening()
    }

    func startListening(languageCode: String) {
        stopListening()
        self.languageCode = languageCode
        isListening = true
        startSegment()
    }

    private func startSegment() {
        sessionToken &+= 1
        let currentToken = sessionToken
        let request = SFSpeechAudioBufferRecognitionRequest()
        self.recognitionRequest = request
        #if DEBUG
        if let recognizeForTesting {
            recognizeForTesting { [weak self] text, isFinal in
                guard let self, self.sessionToken == currentToken else { return }
                self.receiveTranscript(text, isFinal: isFinal)
            }
            return
        }
        #endif

        let locale = Locale(identifier: languageCode)
        let speechRecognizer = SFSpeechRecognizer(locale: locale) ?? SFSpeechRecognizer()
        guard let speechRecognizer, speechRecognizer.isAvailable else {
            stopListening()
            if let onUnavailable {
                onUnavailable()
            } else {
                onError?("当前设备暂不可用系统语音识别，请在设置中检查语音识别或切换云端转写。")
            }
            return
        }
        self.recognizer = speechRecognizer

        request.shouldReportPartialResults = true
        request.addsPunctuation = true
        if speechRecognizer.supportsOnDeviceRecognition {
            request.requiresOnDeviceRecognition = true
        }
        self.recognitionTask = speechRecognizer.recognitionTask(with: request) { [weak self] result, error in
            Task { @MainActor [weak self] in
                guard let self, self.isListening, self.sessionToken == currentToken else { return }
                if let result {
                    self.receiveTranscript(result.bestTranscription.formattedString, isFinal: result.isFinal)
                    if result.isFinal { return }
                }
                if let error {
                    self.receiveRecognitionError(error as NSError)
                }
            }
        }
    }

    func receiveRecognitionError(_ error: NSError) {
        guard isListening else { return }
        let noSpeech = error.domain == "kAFAssistantErrorDomain" && error.code == 1110
        // The converter's tail can open a silent segment after an already finalized sentence.
        if requiresFinalResult && noSpeech && !didRequestCommit && isPushToTalk && latestPartialText.isEmpty {
            // Silence while the button is still held ends only this segment. The next buffer opens another.
            endSegment()
        } else if requiresFinalResult && noSpeech && didRequestCommit && !accumulatedFinal.isEmpty && latestPartialText.isEmpty {
            receiveTranscript("", isFinal: true)
        } else if !requiresFinalResult && (!latestPartialText.isEmpty || noSpeech) {
            receiveTranscript(latestPartialText, isFinal: true)
        } else {
            stopListening()
            onError?("语音识别中断：\(error.localizedDescription)")
        }
    }

    private var combinedText: String {
        Self.joinTranscript(accumulatedFinal, latestPartialText)
    }

    private func receiveTranscript(_ text: String, isFinal: Bool) {
        let transcript = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if requiresFinalResult && isFinal && transcript.isEmpty { latestPartialText = "" }
        if !transcript.isEmpty && transcript != latestPartialText {
            latestPartialText = transcript
            onPartialTranscript?(combinedText)
            if !isFinal && !isPushToTalk && !isSpeechActive && !didRequestCommit {
                scheduleEndpointTimer(for: combinedText)
            }
        }
        guard isFinal else { return }
        if isPushToTalk && !didRequestCommit {
            // A system segment can end while the user is still holding the turn.
            accumulatedFinal = combinedText
            endSegment()
        } else if endpointSilenceFloorSeconds > 0 && !didRequestCommit {
            if combinedText.isEmpty {
                handleNoSpeech(languageCode: languageCode)
            } else {
                accumulatedFinal = combinedText
                endSegment()
                if !isSpeechActive && endpointTimer == nil {
                    scheduleEndpointTimer(for: accumulatedFinal)
                }
            }
        } else if transcript.isEmpty && accumulatedFinal.isEmpty {
            handleNoSpeech(languageCode: languageCode)
        } else {
            finalizeTranscript(combinedText)
        }
    }

    func appendAudioBuffer(_ buffer: AVAudioPCMBuffer) {
        guard isListening, !didRequestCommit else { return }
        if recognitionRequest == nil { startSegment() }
        recognitionRequest?.append(buffer)
    }

    func notifySpeechActivity(_ isSpeaking: Bool) {
        guard isListening, !didRequestCommit else { return }
        isSpeechActive = isSpeaking
        if isSpeaking {
            endpointTimer?.cancel()
            endpointTimer = nil
        } else if !isPushToTalk && !combinedText.isEmpty {
            scheduleEndpointTimer(for: combinedText)
        }
    }

    func commitNow() {
        guard isListening, !didRequestCommit else { return }
        if requiresFinalResult || latestPartialText.isEmpty, let recognitionRequest {
            didRequestCommit = true
            recognitionRequest.endAudio()
        } else if combinedText.isEmpty {
            stopListening()
            onError?("未识别到清晰语音，请再说一次。")
        } else {
            finalizeTranscript(combinedText)
        }
    }

    func stopListening() {
        isListening = false
        isSpeechActive = false
        didRequestCommit = false
        accumulatedFinal = ""
        endpointTimer?.cancel()
        endpointTimer = nil
        endSegment()
    }

    private func endSegment() {
        sessionToken &+= 1
        recognitionRequest?.endAudio()
        recognitionRequest = nil
        recognitionTask?.cancel()
        recognitionTask = nil
        latestPartialText = ""
    }

    private func handleNoSpeech(languageCode: String) {
        let waitingForCommit = didRequestCommit
        stopListening()
        if waitingForCommit {
            onError?("未识别到清晰语音，请再说一次。")
            return
        }
        endpointTimer = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(600))
            guard let self, !Task.isCancelled else { return }
            self.startListening(languageCode: languageCode)
        }
    }

    // Silence belongs to the utterance. The next microphone buffer can open a new
    // recognition segment even if the user never resumes speaking.
    private func scheduleEndpointTimer(for transcript: String) {
        endpointTimer?.cancel()
        let silenceSeconds = VoiceSemanticEndpointingPolicy.recommendedSilenceDuration(
            forPartialTranscript: transcript,
            patienceFloorSeconds: endpointSilenceFloorSeconds
        )
        endpointTimer = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(Int((silenceSeconds * 1000).rounded())))
            guard let self, !Task.isCancelled else { return }
            self.endpointTimer = nil
            guard self.isListening, !self.isPushToTalk, !self.didRequestCommit else { return }
            let final = self.combinedText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !final.isEmpty else { return }
            self.finalizeTranscript(final)
        }
    }

    private func finalizeTranscript(_ text: String) {
        stopListening()
        onFinalTranscript?(text)
    }
}

// MARK: - Track 2: Cloud OpenAI-Compatible Whisper ASR (/v1/audio/transcriptions)

@MainActor
final class CloudWhisperASRService: VoiceASRServiceProtocol {
    var onPartialTranscript: ((String) -> Void)?
    var onFinalTranscript: ((String) -> Void)?
    var onError: ((String) -> Void)?

    private let configProvider: @MainActor () -> (baseUrl: String, apiKey: String?, model: String)
    private let urlSession: URLSession

    private var isListening = false
    private var isPushToTalk = false
    private var hasDetectedSpeech = false
    private var pcmSamples16k: [Int16] = []
    private var nextSourceFrame = 0.0
    private var sourceSampleRate = 0.0
    private var languageCode = "zh"
    private var silenceTimer: Task<Void, Never>?
    private var uploadTask: Task<Void, Never>?
    private var sessionToken = 0
    private var endpointSilenceFloorSeconds: TimeInterval = 0

    init(
        configProvider: @escaping @MainActor () -> (baseUrl: String, apiKey: String?, model: String),
        urlSession: URLSession = .shared
    ) {
        self.configProvider = configProvider
        self.urlSession = urlSession
    }

    func setPushToTalkMode(_ enabled: Bool) {
        isPushToTalk = enabled
        if enabled {
            silenceTimer?.cancel()
            silenceTimer = nil
        }
    }

    func setEndpointSilenceFloor(_ seconds: TimeInterval) {
        endpointSilenceFloorSeconds = max(0, seconds)
    }

    func teardown() {
        endpointSilenceFloorSeconds = 0
        stopListening()
    }

    func startListening(languageCode: String) {
        stopListening()
        sessionToken &+= 1
        isListening = true
        hasDetectedSpeech = false
        pcmSamples16k.removeAll(keepingCapacity: true)
        self.languageCode = String(languageCode.prefix(2))
    }

    func appendAudioBuffer(_ buffer: AVAudioPCMBuffer) {
        guard isListening, let floats = buffer.floatChannelData?[0], buffer.frameLength > 0 else { return }
        let srcRate = buffer.format.sampleRate
        guard srcRate > 0 else { return }
        if sourceSampleRate != srcRate {
            sourceSampleRate = srcRate
            nextSourceFrame = 0
        }
        let count = Int(buffer.frameLength)
        let ratio = srcRate / 16_000
        let maxSamples = 16_000 * 30
        // Whisper has no partial text. Keep the audio across pauses for a single explicit upload.
        while nextSourceFrame < Double(count), isPushToTalk || pcmSamples16k.count < maxSamples {
            let sample = max(-1.0, min(1.0, floats[Int(nextSourceFrame)]))
            pcmSamples16k.append(Int16(sample * 32767.0))
            nextSourceFrame += ratio
        }
        nextSourceFrame -= Double(count)
        guard !isPushToTalk else { return }
        if !hasDetectedSpeech && pcmSamples16k.count > 8_000 {
            pcmSamples16k.removeFirst(pcmSamples16k.count - 8_000)
        } else if pcmSamples16k.count == maxSamples {
            commitNow()
        }
    }

    func notifySpeechActivity(_ isSpeaking: Bool) {
        guard isListening else { return }
        if isSpeaking {
            hasDetectedSpeech = true
            silenceTimer?.cancel()
            silenceTimer = nil
            onPartialTranscript?("正在聆听…")
        } else if hasDetectedSpeech && !isPushToTalk {
            let token = sessionToken
            let silenceSeconds = VoiceSemanticEndpointingPolicy.effectiveSilenceDuration(
                baseSeconds: VoiceSemanticEndpointingPolicy.regularSilenceSeconds,
                patienceFloorSeconds: endpointSilenceFloorSeconds
            )
            silenceTimer?.cancel()
            silenceTimer = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(Int((silenceSeconds * 1000).rounded())))
                guard let self, !Task.isCancelled, self.isListening, self.sessionToken == token else { return }
                self.commitNow()
            }
        }
    }

    func commitNow() {
        guard isListening else { return }
        // Require at least ~0.25s of audio before uploading.
        guard pcmSamples16k.count >= 4_000 else {
            pcmSamples16k.removeAll(keepingCapacity: true)
            hasDetectedSpeech = false
            onError?("未识别到清晰语音，请再说一次。")
            return
        }
        let samples = pcmSamples16k
        let lang = languageCode
        let config = configProvider()
        let token = sessionToken
        isListening = false
        silenceTimer?.cancel()
        silenceTimer = nil
        pcmSamples16k.removeAll(keepingCapacity: true)
        hasDetectedSpeech = false
        sourceSampleRate = 0
        nextSourceFrame = 0
        onPartialTranscript?("正在云端转写…")

        let wavData = WAVAudioEncoder.encodeMono16BitPCM(samples: samples, sampleRate: 16_000)
        uploadTask = Task { [weak self] in
            do {
                let text = try await Self.transcribe(
                    wavData: wavData,
                    baseUrl: config.baseUrl,
                    apiKey: config.apiKey,
                    model: config.model,
                    language: lang,
                    session: self?.urlSession ?? .shared
                )
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    guard let self, self.sessionToken == token else { return }
                    let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if cleaned.isEmpty {
                        self.onError?("未识别到清晰语音，请再说一次。")
                    } else {
                        self.onFinalTranscript?(cleaned)
                    }
                }
            } catch is CancellationError {
                return
            } catch {
                await MainActor.run {
                    guard let self, self.sessionToken == token else { return }
                    self.onError?("云端转写失败：\(error.localizedDescription)")
                }
            }
        }
    }

    func stopListening() {
        sessionToken &+= 1
        isListening = false
        hasDetectedSpeech = false
        silenceTimer?.cancel()
        silenceTimer = nil
        uploadTask?.cancel()
        uploadTask = nil
        pcmSamples16k.removeAll(keepingCapacity: false)
    }

    nonisolated static func buildTranscriptionEndpoint(baseUrl: String) -> URL? {
        CloudTTSClient.httpEndpoint(baseUrl: baseUrl, appending: "/audio/transcriptions")
    }

    private nonisolated static func transcribe(
        wavData: Data,
        baseUrl: String,
        apiKey: String?,
        model: String,
        language: String,
        session: URLSession
    ) async throws -> String {
        let key = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !key.isEmpty else {
            throw CloudTTSError.missingApiKey(providerName: "云端语音转写")
        }
        guard let url = buildTranscriptionEndpoint(baseUrl: baseUrl) else {
            throw CloudTTSError.invalidURL(baseUrl)
        }

        let boundary = "AmberVoiceASR-\(UUID().uuidString)"
        var body = Data()
        func appendField(name: String, value: String) {
            body.append(Data("--\(boundary)\r\n".utf8))
            body.append(Data("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n".utf8))
            body.append(Data("\(value)\r\n".utf8))
        }
        appendField(name: "model", value: model)
        if !language.isEmpty {
            appendField(name: "language", value: language)
        }
        body.append(Data("--\(boundary)\r\n".utf8))
        body.append(Data("Content-Disposition: form-data; name=\"file\"; filename=\"speech.wav\"\r\n".utf8))
        body.append(Data("Content-Type: audio/wav\r\n\r\n".utf8))
        body.append(wavData)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))

        var request = URLRequest(url: url, timeoutInterval: 20)
        request.httpMethod = "POST"
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.httpBody = body

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw CloudTTSError.invalidResponse("非 HTTP 响应")
        }
        guard (200...299).contains(http.statusCode) else {
            let msg = String(decoding: data.prefix(200), as: UTF8.self).replacingOccurrences(of: key, with: "••••")
            throw CloudTTSError.httpError(statusCode: http.statusCode, message: msg)
        }
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let text = json["text"] as? String {
            return text
        }
        if http.mimeType == "text/plain" {
            return String(decoding: data, as: UTF8.self)
        }
        throw CloudTTSError.invalidResponse("缺少转写文本")
    }
}
