import AVFoundation
import Foundation
import os

private let geminiTranscribeLogger = Logger(subsystem: "app.amber.ios", category: "GeminiTranscribeLive")

// MARK: - Custom Vocabulary Sanitizer (Contract Section 3)

enum GeminiTranscribeCustomVocabularyBuilder {
    static let defaultMaxCount = 100
    static let hardProtocolMaxCount = 1_000
    static let minTermLength = 2
    static let maxTermLength = 40

    private static let caseInsensitiveBlockedSubstrings: [String] = [
        "sk-",
        "ghp_",
        "gho_",
        "xox",
        "bearer ",
        "http://",
        "https://"
    ]

    private static let caseSensitiveBlockedSubstrings: [String] = [
        "AIza",
        "eyJ"
    ]

    private static let blockedCharacters = CharacterSet(charactersIn: "{}[]/\\=@")

    static func build(
        agentDisplayName: String? = nil,
        agentAliases: [String] = [],
        userNickname: String? = nil,
        extraTerms: [String] = [],
        maxCount: Int = defaultMaxCount
    ) -> [String] {
        var candidates: [String] = ["Amber"]
        if let agentDisplayName {
            candidates.append(agentDisplayName)
        }
        candidates.append(contentsOf: agentAliases)
        if let userNickname {
            candidates.append(userNickname)
        }
        candidates.append(contentsOf: extraTerms)
        return sanitize(candidates, maxCount: maxCount)
    }

    static func sanitize(_ rawTerms: [String], maxCount: Int = defaultMaxCount) -> [String] {
        let cap = min(max(0, maxCount), hardProtocolMaxCount)
        guard cap > 0 else { return [] }

        var seen = Set<String>()
        var result: [String] = []
        result.reserveCapacity(min(rawTerms.count, cap))

        for raw in rawTerms {
            guard result.count < cap else { break }
            guard let cleaned = sanitizeTerm(raw) else { continue }
            let dedupeKey = cleaned.lowercased()
            if seen.insert(dedupeKey).inserted {
                result.append(cleaned)
            }
        }
        return result
    }

    private static func sanitizeTerm(_ raw: String) -> String? {
        if raw.contains(where: \.isNewline) {
            return nil
        }
        let collapsed = raw
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard collapsed.count >= minTermLength, collapsed.count <= maxTermLength else {
            return nil
        }
        if collapsed.contains("://") {
            return nil
        }
        if collapsed.unicodeScalars.contains(where: { blockedCharacters.contains($0) }) {
            return nil
        }
        for token in caseSensitiveBlockedSubstrings where collapsed.contains(token) {
            return nil
        }
        let lowered = collapsed.lowercased()
        for token in caseInsensitiveBlockedSubstrings where lowered.contains(token) {
            return nil
        }
        if hasConsecutiveAsciiDigits(in: collapsed, minRun: 8) {
            return nil
        }
        return collapsed
    }

    private static func hasConsecutiveAsciiDigits(in text: String, minRun: Int) -> Bool {
        var run = 0
        for scalar in text.unicodeScalars {
            if scalar.value >= 48 && scalar.value <= 57 {
                run += 1
                if run >= minRun {
                    return true
                }
            } else {
                run = 0
            }
        }
        return false
    }
}

// MARK: - Wire Protocol (Contract Section 2)

enum GeminiTranscribeServerEvent: Equatable, Sendable {
    case setupComplete
    case interimInputTranscription(String)
    case inputTranscription(text: String, languageCode: String?)
    case turnComplete
    case sessionResumptionUpdate(handle: String?, resumable: Bool)
    case goAway(timeLeftSeconds: Double?)
    case serverError(code: Int?, status: String?, message: String)
}

enum GeminiTranscribeErrorDisposition: Equatable, Sendable {
    case unrecoverableFallback(notice: String)
    case limitedRetryThenFallback(maxRetries: Int, notice: String)
    case recoverableReconnect(notice: String)
}

enum GeminiTranscribeWireProtocol {
    static let modelId = "gemini-transcribe-live-1"
    static let fullModelName = "models/gemini-transcribe-live-1"
    static let inputAudioMimeType = GeminiLiveWireProtocol.inputAudioMimeType
    static let targetSampleRate: Double = 16_000
    static let maxProtocolVocabularyCount = GeminiTranscribeCustomVocabularyBuilder.hardProtocolMaxCount

    // User-facing notices strictly aligned to Contract Table 2.6.
    static let missingKeyNotice = "未配置 Gemini API Key，已改用系统语音识别"
    static let invalidKeyNotice = "Gemini 语音识别密钥无效，已临时切回系统识别"
    static let unsupportedEndpointNotice = "当前接口暂不支持 Gemini 语音识别，已切回系统识别"
    static let rateLimitedNotice = "Gemini 语音识别繁忙，已临时切回系统识别"
    static let networkFallbackNotice = "网络不稳定，已临时切回系统识别"
    static let systemUnavailableNotice = "语音识别暂不可用，请检查网络或系统语音权限"

    static func webSocketURL(baseUrl: String, apiKey: String) -> URL? {
        GeminiLiveWireProtocol.webSocketURL(baseUrl: baseUrl, apiKey: apiKey)
    }

    static func upgradeHeaders(apiKey: String) -> [String: String] {
        GeminiLiveWireProtocol.upgradeHeaders(apiKey: apiKey)
    }

    static func redactSecrets(in text: String, apiKey: String? = nil) -> String {
        var sanitized = text
        if let apiKey, !apiKey.isEmpty {
            sanitized = sanitized.replacingOccurrences(of: apiKey, with: "••••")
        }
        if let regex = try? NSRegularExpression(pattern: #"([?&]key=)[^&\s]+"#, options: .caseInsensitive) {
            let range = NSRange(sanitized.startIndex..., in: sanitized)
            sanitized = regex.stringByReplacingMatches(in: sanitized, range: range, withTemplate: "$1••••")
        }
        return sanitized
    }

    /// Builds the frozen `setup` handshake frame for `gemini-transcribe-live-1`.
    /// Strictly omits `mode` (defaults to VERBATIM), `wordTimestamp`, `diarization`, `sourceText`.
    static func buildSetupMessage(
        customVocabulary: [String] = [],
        resumptionHandle: String? = nil
    ) -> [String: Any] {
        let sanitizedVocabulary = GeminiTranscribeCustomVocabularyBuilder.sanitize(
            customVocabulary,
            maxCount: maxProtocolVocabularyCount
        )
        var inputAudioTranscription: [String: Any] = [
            "languageCodes": [String]()
        ]
        if !sanitizedVocabulary.isEmpty {
            inputAudioTranscription["customVocabulary"] = sanitizedVocabulary
        }

        let sessionResumption: [String: Any]
        if let handle = resumptionHandle?.trimmingCharacters(in: .whitespacesAndNewlines), !handle.isEmpty {
            sessionResumption = ["handle": handle]
        } else {
            sessionResumption = [:]
        }

        let setup: [String: Any] = [
            "model": fullModelName,
            "generationConfig": [
                "responseModalities": ["TEXT"]
            ],
            "inputAudioTranscription": inputAudioTranscription,
            "realtimeInputConfig": [
                "automaticActivityDetection": [
                    "disabled": false
                ]
            ],
            "sessionResumption": sessionResumption
        ]
        return ["setup": setup]
    }

    /// Builds a `realtimeInput.audio` frame (16kHz 16-bit LE mono PCM). Never emits deprecated `media`.
    static func buildRealtimeAudioMessage(pcm16kData: Data) -> [String: Any] {
        GeminiLiveWireProtocol.buildRealtimeAudioMessage(pcm16kData: pcm16kData)
    }

    /// Builds the Hybrid VAD end-of-stream signal for fast finalization.
    static func buildAudioStreamEndMessage() -> [String: Any] {
        [
            "realtimeInput": [
                "audioStreamEnd": true
            ]
        ]
    }

    /// Parses one JSON server frame into zero or more ordered `GeminiTranscribeServerEvent` values.
    /// Accepts both camelCase (standard WebSocket JSON) and snake_case fields.
    static func parseServerMessage(_ data: Data) -> [GeminiTranscribeServerEvent] {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return []
        }

        var events: [GeminiTranscribeServerEvent] = []

        if let errorObj = root["error"] as? [String: Any] {
            let code = errorObj["code"] as? Int
            let status = errorObj["status"] as? String
            let message = (errorObj["message"] as? String)
                ?? status
                ?? "Gemini Transcribe Live error"
            events.append(.serverError(code: code, status: status, message: message))
            return events
        }

        if root["setupComplete"] != nil || root["setup_complete"] != nil {
            events.append(.setupComplete)
        }

        if let resumption = dictionary(in: root, keys: ["sessionResumptionUpdate", "session_resumption_update"]) {
            let rawHandle = string(in: resumption, keys: ["newHandle", "new_handle"])?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let handle = (rawHandle?.isEmpty == false) ? rawHandle : nil
            let resumable = (resumption["resumable"] as? Bool) ?? true
            events.append(.sessionResumptionUpdate(handle: handle, resumable: resumable))
        }

        if let goAway = dictionary(in: root, keys: ["goAway", "go_away"]) {
            let rawDuration = string(in: goAway, keys: ["timeLeft", "time_left"])
            let timeLeft = GeminiLiveWireProtocol.parseProtobufDurationSeconds(rawDuration)
            events.append(.goAway(timeLeftSeconds: timeLeft))
        }

        if let serverContent = dictionary(in: root, keys: ["serverContent", "server_content"]) {
            if let interim = dictionary(
                in: serverContent,
                keys: ["interimInputTranscription", "interim_input_transcription"]
            ) {
                let text = (interim["text"] as? String) ?? ""
                events.append(.interimInputTranscription(text))
            }

            if let finalObj = dictionary(
                in: serverContent,
                keys: ["inputTranscription", "input_transcription"]
            ) {
                let text = (finalObj["text"] as? String) ?? ""
                let lang = string(in: finalObj, keys: ["languageCode", "language_code"])
                events.append(.inputTranscription(text: text, languageCode: lang))
            }

            let turnComplete = (serverContent["turnComplete"] as? Bool == true)
                || (serverContent["turn_complete"] as? Bool == true)
                || (serverContent["generationComplete"] as? Bool == true)
                || (serverContent["generation_complete"] as? Bool == true)
            if turnComplete {
                events.append(.turnComplete)
            }
        }

        return events
    }

    static func classifyError(
        code: Int? = nil,
        status: String? = nil,
        detail: String,
        isInitialConnection: Bool
    ) -> GeminiTranscribeErrorDisposition {
        let upperStatus = status?.uppercased() ?? ""
        let lowered = detail.lowercased()

        let isAuthFailure = code == 401 || code == 403 || code == 1008
            || upperStatus == "UNAUTHENTICATED" || upperStatus == "PERMISSION_DENIED"
            || lowered.contains("http 401") || lowered.contains("http 403")
            || lowered.contains("ws 1008")
            || lowered.contains("unauthenticated") || lowered.contains("permission_denied")
            || lowered.contains("api key not valid") || lowered.contains("invalid api key")
        if isAuthFailure {
            return .unrecoverableFallback(notice: invalidKeyNotice)
        }

        let isUnsupportedFailure = code == 404 || code == 400
            || upperStatus == "INVALID_ARGUMENT" || upperStatus == "NOT_FOUND"
            || lowered.contains("http 404") || lowered.contains("http 400")
            || lowered.contains("invalid_argument") || lowered.contains("not_found")
            || lowered.contains("not found") || lowered.contains("unsupported")
        if isUnsupportedFailure {
            return .unrecoverableFallback(notice: unsupportedEndpointNotice)
        }

        let isRateLimited = code == 429
            || upperStatus == "RESOURCE_EXHAUSTED"
            || lowered.contains("http 429") || lowered.contains("resource_exhausted")
            || lowered.contains("too many requests") || lowered.contains("quota")
        if isRateLimited {
            if isInitialConnection {
                return .unrecoverableFallback(notice: rateLimitedNotice)
            }
            return .limitedRetryThenFallback(maxRetries: 1, notice: rateLimitedNotice)
        }

        return .recoverableReconnect(notice: networkFallbackNotice)
    }

    private static func dictionary(in object: [String: Any], keys: [String]) -> [String: Any]? {
        for key in keys {
            if let value = object[key] as? [String: Any] {
                return value
            }
        }
        return nil
    }

    private static func string(in object: [String: Any], keys: [String]) -> String? {
        for key in keys {
            if let value = object[key] as? String {
                return value
            }
        }
        return nil
    }
}

// MARK: - 16 kHz Int16 LE PCM Resampler & Chunker (Float32 / Int16 / Int32)

struct GeminiTranscribePCM16kChunker: Sendable {
    static let targetSampleRate: Double = 16_000
    /// 100 ms at 16 kHz mono Int16 = 1,600 frames = 3,200 bytes.
    static let defaultChunkByteCount = 3_200

    let chunkByteCount: Int
    private var pendingBytes = Data()
    private var sourceSampleRate: Double = 0
    private var nextSourceFrame: Double = 0
    private var previousSourceSample: Float = 0

    init(chunkDurationMs: Int = 100) {
        let clampedMs = min(max(chunkDurationMs, 40), 200)
        self.chunkByteCount = Int(Self.targetSampleRate) * clampedMs / 1_000 * MemoryLayout<Int16>.size
    }

    mutating func reset() {
        pendingBytes.removeAll(keepingCapacity: true)
        sourceSampleRate = 0
        nextSourceFrame = 0
        previousSourceSample = 0
    }

    /// Converts an incoming hardware buffer (Float32 / Int16 / Int32, interleaved or non-interleaved)
    /// into raw 16 kHz Int16 LE mono PCM bytes without chunking.
    mutating func convertToPCM16k(_ buffer: AVAudioPCMBuffer) -> Data {
        let frameCount = Int(buffer.frameLength)
        let srcRate = buffer.format.sampleRate
        guard frameCount > 0, srcRate > 0 else { return Data() }

        if sourceSampleRate != srcRate {
            sourceSampleRate = srcRate
            nextSourceFrame = 0
            previousSourceSample = 0
        }

        let isInterleaved = buffer.format.isInterleaved
        let stride = isInterleaved ? max(1, Int(buffer.format.channelCount)) : 1
        let ratio = srcRate / Self.targetSampleRate

        // Exact 16 kHz Int16 fast path (zero rounding loss).
        if abs(ratio - 1.0) < 1e-6, nextSourceFrame == 0, let int16Ptr = buffer.int16ChannelData?[0] {
            var output = Data(capacity: frameCount * MemoryLayout<Int16>.size)
            for idx in 0..<frameCount {
                var sample = int16Ptr[idx * stride].littleEndian
                withUnsafeBytes(of: &sample) { output.append(contentsOf: $0) }
            }
            return output
        }

        let estimatedOutFrames = max(1, Int(ceil(Double(frameCount) / ratio)) + 2)
        var output = Data()
        output.reserveCapacity(estimatedOutFrames * MemoryLayout<Int16>.size)

        if let floatPtr = buffer.floatChannelData?[0] {
            resample(frameCount: frameCount, ratio: ratio, output: &output) { index in
                floatPtr[index * stride]
            }
        } else if let int16Ptr = buffer.int16ChannelData?[0] {
            let scale: Float = 1.0 / 32768.0
            resample(frameCount: frameCount, ratio: ratio, output: &output) { index in
                Float(int16Ptr[index * stride]) * scale
            }
        } else if let int32Ptr = buffer.int32ChannelData?[0] {
            let scale: Float = 1.0 / 2147483648.0
            resample(frameCount: frameCount, ratio: ratio, output: &output) { index in
                Float(int32Ptr[index * stride]) * scale
            }
        }

        return output
    }

    mutating func append(_ buffer: AVAudioPCMBuffer) -> [Data] {
        let pcm = convertToPCM16k(buffer)
        guard !pcm.isEmpty else { return [] }
        return appendPCM16k(pcm)
    }

    mutating func appendPCM16k(_ pcm: Data) -> [Data] {
        guard !pcm.isEmpty else { return [] }
        pendingBytes.append(pcm)
        var chunks: [Data] = []
        while pendingBytes.count >= chunkByteCount {
            let chunk = Data(pendingBytes.prefix(chunkByteCount))
            pendingBytes.removeFirst(chunkByteCount)
            chunks.append(chunk)
        }
        return chunks
    }

    mutating func flushRemaining() -> Data? {
        guard !pendingBytes.isEmpty else { return nil }
        let trailing = pendingBytes
        pendingBytes.removeAll(keepingCapacity: true)
        return trailing
    }

    private mutating func resample(
        frameCount: Int,
        ratio: Double,
        output: inout Data,
        sampleAt: (Int) -> Float
    ) {
        let countDouble = Double(frameCount)
        while nextSourceFrame < countDouble {
            let lowerIndex = Int(nextSourceFrame.rounded(.down))
            let frac = Float(nextSourceFrame - Double(lowerIndex))
            // A fractional position at the end of the tap needs the first sample of the next tap.
            if lowerIndex == frameCount - 1 && frac > 0 { break }
            let s0 = lowerIndex < 0 ? previousSourceSample : sampleAt(lowerIndex)
            let s1 = frac == 0 ? s0 : sampleAt(lowerIndex + 1)
            let interpolated = s0 + (s1 - s0) * frac
            let clamped = max(-1.0 as Float, min(1.0 as Float, interpolated))
            let scaled = clamped >= 0 ? clamped * 32767.0 : clamped * 32768.0
            let int16Value = Int16(max(-32768, min(32767, Int(scaled.rounded()))))
            var le = int16Value.littleEndian
            withUnsafeBytes(of: &le) { output.append(contentsOf: $0) }
            nextSourceFrame += ratio
        }
        previousSourceSample = sampleAt(frameCount - 1)
        nextSourceFrame -= countDouble
    }
}

// MARK: - Bounded Pre-Roll Ring Buffer

struct PCM16kRingBuffer: Sendable {
    let maxBytes: Int
    private var storage = Data()

    init(maxBytes: Int) {
        self.maxBytes = max(0, maxBytes)
    }

    var byteCount: Int { storage.count }
    var isEmpty: Bool { storage.isEmpty }

    mutating func append(_ data: Data) {
        guard maxBytes > 0, !data.isEmpty else { return }
        if data.count >= maxBytes {
            storage = Data(data.suffix(maxBytes))
            return
        }
        storage.append(data)
        if storage.count > maxBytes {
            storage.removeFirst(storage.count - maxBytes)
        }
    }

    mutating func drainChunks(maxChunkBytes: Int = GeminiTranscribePCM16kChunker.defaultChunkByteCount) -> [Data] {
        guard !storage.isEmpty else { return [] }
        let step = max(2, maxChunkBytes)
        var result: [Data] = []
        var offset = storage.startIndex
        while offset < storage.endIndex {
            let end = storage.index(offset, offsetBy: step, limitedBy: storage.endIndex) ?? storage.endIndex
            result.append(Data(storage[offset..<end]))
            offset = end
        }
        storage.removeAll(keepingCapacity: true)
        return result
    }

    mutating func clear() {
        storage.removeAll(keepingCapacity: true)
    }
}

// MARK: - GeminiTranscribeLiveASRService (Contract Sections 2 & 5.1)

@MainActor
final class GeminiTranscribeLiveASRService: VoiceASRServiceProtocol {
    struct TimingConfig: Sendable {
        var setupTimeoutSeconds: TimeInterval = 10.0
        var serverFinalMergeWindowSeconds: TimeInterval = 0.55
        var audioStreamEndFallbackSeconds: TimeInterval = 0.60
        var maxSessionAgeSeconds: TimeInterval = 560.0 // 9m 20s
        var reconnectBackoffSeconds: [TimeInterval] = [1.0, 2.5, 5.0]
        var silenceDurationProvider: @Sendable (String) -> TimeInterval = {
            VoiceSemanticEndpointingPolicy.recommendedSilenceDuration(forPartialTranscript: $0)
        }
    }

    /// 1.5s at 16kHz Int16 mono = 48,000 bytes (handshake pre-roll).
    static let handshakePreRollMaxBytes = 48_000
    /// 300ms at 16kHz Int16 mono = 9,600 bytes (barge-in pre-roll during `.speaking`).
    static let bargeInPreRollMaxBytes = 9_600

    var onPartialTranscript: ((String) -> Void)?
    var onFinalTranscript: ((String) -> Void)?
    var onError: ((String) -> Void)?
    var onFallbackToSystemRequested: ((String) -> Void)?
    var usesPreRollBargeIn: Bool { true }

    private let configurationProvider: @MainActor () -> IOSGeminiLiveConfiguration?
    private let customVocabulary: [String]
    private let webSocketFactory: @MainActor () -> any GeminiLiveWebSocketTransporting
    private let timing: TimingConfig
    private let nowProvider: @MainActor () -> TimeInterval

    // WebSocket connection state (kept warm across turns within a call)
    private var webSocket: (any GeminiLiveWebSocketTransporting)?
    private var outboundTask: Task<Void, Never>?
    private var connectionGeneration = 0
    private var isConnecting = false
    private var isSetupComplete = false
    private var hasCompletedInitialSetup = false
    private var isTornDown = false
    private var didTriggerFallback = false
    private var connectedAtUptime: TimeInterval?
    private var latestResumptionHandle: String?
    private var attemptedResumptionOnCurrentConnect = false
    private var rolloverPending = false
    private var consecutiveReconnectAttempts = 0
    private var rateLimitRetryCount = 0

    // Audio chunking & pre-roll buffers
    private var chunker = GeminiTranscribePCM16kChunker(chunkDurationMs: 100)
    private var handshakePreRoll = PCM16kRingBuffer(maxBytes: handshakePreRollMaxBytes)
    private var bargeInPreRoll = PCM16kRingBuffer(maxBytes: bargeInPreRollMaxBytes)

    // Utterance & Hybrid VAD state machine
    private var isListening = false
    private var isPushToTalk = false
    private var isSpeechActive = false
    private var isAgentSpeaking = false
    private var allowSpeakingBargeIn = false
    private var isSpeakingGated = false
    private var awaitingServerFinal = false
    private var isStoppingForCommit = false
    private var hasOpenAudioStream = false
    private var utteranceToken = 0
    private var accumulatedFinal = ""
    private var interimText = ""
    private var endpointSilenceFloorSeconds: TimeInterval = 0

    // Timers
    private var setupTimeoutTask: Task<Void, Never>?
    private var sessionAgeTask: Task<Void, Never>?
    private var reconnectTask: Task<Void, Never>?
    private var silenceTimerTask: Task<Void, Never>?
    private var mergeWindowTask: Task<Void, Never>?
    private var streamEndFallbackTask: Task<Void, Never>?

    init(
        configurationProvider: @escaping @MainActor () -> IOSGeminiLiveConfiguration?,
        customVocabulary: [String] = ["Amber"],
        webSocketFactory: @escaping @MainActor () -> any GeminiLiveWebSocketTransporting = {
            URLSessionGeminiLiveWebSocketClient()
        },
        timing: TimingConfig = TimingConfig(),
        nowProvider: @escaping @MainActor () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) {
        self.configurationProvider = configurationProvider
        self.customVocabulary = GeminiTranscribeCustomVocabularyBuilder.sanitize(customVocabulary)
        self.webSocketFactory = webSocketFactory
        self.timing = timing
        self.nowProvider = nowProvider
    }

    // MARK: - VoiceASRServiceProtocol

    func startListening(languageCode _: String) {
        guard !isTornDown, !didTriggerFallback else { return }

        cancelUtteranceTimers()
        utteranceToken &+= 1
        accumulatedFinal = ""
        interimText = ""
        awaitingServerFinal = false
        isStoppingForCommit = false
        isSpeechActive = false
        chunker.reset()
        bargeInPreRoll.clear()
        isListening = true

        if isAgentSpeaking {
            isSpeakingGated = true
        } else {
            isSpeakingGated = false
        }

        if rolloverPending || isConnectionPastMaxAge {
            performSilentRollover()
        } else if !isSetupComplete && !isConnecting && reconnectTask == nil {
            connectSocket(useResumptionHandle: latestResumptionHandle != nil)
        }
    }

    func appendAudioBuffer(_ buffer: AVAudioPCMBuffer) {
        guard !isTornDown, !didTriggerFallback, isListening, !awaitingServerFinal else { return }
        guard buffer.frameLength > 0 else { return }

        if isSpeakingGated {
            guard allowSpeakingBargeIn else {
                // Speaking without automatic barge-in allowed: zero uplink, zero echo leak.
                return
            }
            let pcm = chunker.convertToPCM16k(buffer)
            if !pcm.isEmpty {
                bargeInPreRoll.append(pcm)
            }
            return
        }

        let chunks = chunker.append(buffer)
        guard !chunks.isEmpty else { return }

        if isSetupComplete {
            for chunk in chunks {
                sendAudioChunk(chunk)
            }
        } else {
            for chunk in chunks {
                handshakePreRoll.append(chunk)
            }
            if !isConnecting && reconnectTask == nil {
                connectSocket(useResumptionHandle: latestResumptionHandle != nil)
            }
        }
    }

    func notifySpeechActivity(_ isSpeaking: Bool) {
        guard !isTornDown, !didTriggerFallback, isListening, !isSpeakingGated, !isStoppingForCommit else { return }
        isSpeechActive = isSpeaking
        guard !isPushToTalk else { return }

        if isSpeaking {
            silenceTimerTask?.cancel()
            silenceTimerTask = nil
            mergeWindowTask?.cancel()
            mergeWindowTask = nil
        } else if !awaitingServerFinal {
            if !interimText.isEmpty {
                scheduleSilenceTimer(for: currentCombinedTranscript, token: utteranceToken)
            } else if !accumulatedFinal.isEmpty, mergeWindowTask == nil {
                scheduleServerFinalMergeWindow(token: utteranceToken)
            }
        }
    }

    func commitNow() {
        guard !isTornDown, !didTriggerFallback, isListening else { return }
        guard !awaitingServerFinal else { return }

        isStoppingForCommit = true
        isSpeakingGated = false
        silenceTimerTask?.cancel()
        silenceTimerTask = nil
        mergeWindowTask?.cancel()
        mergeWindowTask = nil

        awaitingServerFinal = true
        if let trailing = chunker.flushRemaining() {
            if isSetupComplete {
                sendAudioChunk(trailing)
            } else {
                handshakePreRoll.append(trailing)
            }
        }
        if isSetupComplete {
            requestFinalTranscript(emitEmptyErrorOnTimeout: true)
        }
    }

    /// Keep an idle connection warm, but never resume an abandoned utterance.
    func stopListening() {
        if isListening && (hasOpenAudioStream || awaitingServerFinal || !interimText.isEmpty) {
            // Input finals have no utterance ID. A new listener needs a clean session.
            latestResumptionHandle = nil
            cancelConnectionTimers()
            closeCurrentSocket()
        } else if hasOpenAudioStream {
            sendAudioStreamEnd()
        }
        utteranceToken &+= 1
        isListening = false
        isSpeechActive = false
        isSpeakingGated = false
        awaitingServerFinal = false
        isStoppingForCommit = false
        accumulatedFinal = ""
        interimText = ""
        cancelUtteranceTimers()
        chunker.reset()
        handshakePreRoll.clear()
        bargeInPreRoll.clear()

        if !isTornDown && !didTriggerFallback && (rolloverPending || isConnectionPastMaxAge) {
            performSilentRollover()
        }
    }

    /// Closes the WebSocket and cancels every timer when the voice call ends or falls back.
    func teardown() {
        isTornDown = true
        utteranceToken &+= 1
        isListening = false
        isSpeechActive = false
        isAgentSpeaking = false
        allowSpeakingBargeIn = false
        isSpeakingGated = false
        awaitingServerFinal = false
        isStoppingForCommit = false
        accumulatedFinal = ""
        interimText = ""
        cancelUtteranceTimers()
        cancelConnectionTimers()
        closeCurrentSocket()
        chunker.reset()
        handshakePreRoll.clear()
        bargeInPreRoll.clear()
        latestResumptionHandle = nil
        rolloverPending = false
        endpointSilenceFloorSeconds = 0
    }

    func setEndpointSilenceFloor(_ seconds: TimeInterval) {
        endpointSilenceFloorSeconds = max(0, seconds)
    }

    func setPushToTalkMode(_ enabled: Bool) {
        guard isPushToTalk != enabled else { return }
        isPushToTalk = enabled
        if enabled {
            silenceTimerTask?.cancel()
            silenceTimerTask = nil
            mergeWindowTask?.cancel()
            mergeWindowTask = nil
        }
    }

    func setAgentSpeaking(_ speaking: Bool, allowAutoBargeIn: Bool) {
        let wasSpeaking = isAgentSpeaking
        isAgentSpeaking = speaking
        allowSpeakingBargeIn = allowAutoBargeIn

        if speaking {
            isSpeakingGated = true
            bargeInPreRoll.clear()
            chunker.reset()
            cancelUtteranceTimers()
            accumulatedFinal = ""
            interimText = ""
            awaitingServerFinal = false
            isStoppingForCommit = false
        } else if wasSpeaking && isSpeakingGated {
            // TTS finished naturally without barge-in: discard TTS/silence pre-roll and open normal uplink.
            isSpeakingGated = false
            bargeInPreRoll.clear()
            chunker.reset()
        }
    }

    func notifyBargeInDetected() {
        guard !isTornDown, !didTriggerFallback else { return }
        guard isSpeakingGated, allowSpeakingBargeIn else { return }

        isSpeakingGated = false
        isAgentSpeaking = false
        isListening = true
        isSpeechActive = true
        isStoppingForCommit = false
        awaitingServerFinal = false

        let preRollChunks = bargeInPreRoll.drainChunks(maxChunkBytes: chunker.chunkByteCount)
        if isSetupComplete {
            for chunk in preRollChunks {
                sendAudioChunk(chunk)
            }
        } else {
            for chunk in preRollChunks {
                handshakePreRoll.append(chunk)
            }
            if !isConnecting && reconnectTask == nil {
                connectSocket(useResumptionHandle: latestResumptionHandle != nil)
            }
        }
    }

    // MARK: - Connection & Silent Rollover

    private var isConnectionPastMaxAge: Bool {
        guard let connectedAtUptime else { return false }
        return (nowProvider() - connectedAtUptime) >= timing.maxSessionAgeSeconds
    }

    private var hasActiveSpeechInProgress: Bool {
        guard isListening, !isSpeakingGated else { return false }
        return isSpeechActive || isPushToTalk || !accumulatedFinal.isEmpty || !interimText.isEmpty || awaitingServerFinal
    }

    private func connectSocket(useResumptionHandle: Bool) {
        guard !isTornDown, !didTriggerFallback else { return }
        guard let config = configurationProvider(),
              !config.apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            triggerFallbackToSystem(notice: GeminiTranscribeWireProtocol.missingKeyNotice)
            return
        }
        guard let url = GeminiTranscribeWireProtocol.webSocketURL(baseUrl: config.baseUrl, apiKey: config.apiKey) else {
            triggerFallbackToSystem(notice: GeminiTranscribeWireProtocol.unsupportedEndpointNotice)
            return
        }

        cancelConnectionTimers()
        closeCurrentSocket()

        connectionGeneration &+= 1
        let generation = connectionGeneration
        isConnecting = true
        isSetupComplete = false

        let handleToUse = useResumptionHandle ? latestResumptionHandle : nil
        attemptedResumptionOnCurrentConnect = handleToUse != nil

        let socket = webSocketFactory()
        webSocket = socket

        socket.onMessage = { [weak self] data in
            guard let self, self.connectionGeneration == generation, !self.isTornDown else { return }
            self.handleServerData(data, generation: generation)
        }
        socket.onClosed = { [weak self] detail, recoverable in
            guard let self, self.connectionGeneration == generation, !self.isTornDown else { return }
            self.handleSocketClosed(detail: detail, recoverable: recoverable, generation: generation)
        }

        let headers = GeminiTranscribeWireProtocol.upgradeHeaders(apiKey: config.apiKey)
        let setupPayload = GeminiTranscribeWireProtocol.buildSetupMessage(
            customVocabulary: customVocabulary,
            resumptionHandle: handleToUse
        )

        startSetupTimeout(generation: generation)

        Task { @MainActor [weak self, weak socket] in
            guard let self, let socket, self.connectionGeneration == generation, !self.isTornDown else { return }
            do {
                try await socket.connect(url: url, headers: headers)
                guard self.connectionGeneration == generation, !self.isTornDown else {
                    socket.close()
                    return
                }
                try await socket.send(jsonObject: setupPayload)
            } catch {
                guard self.connectionGeneration == generation, !self.isTornDown else { return }
                let detail = GeminiTranscribeWireProtocol.redactSecrets(
                    in: error.localizedDescription,
                    apiKey: config.apiKey
                )
                self.handleSocketClosed(
                    detail: detail,
                    recoverable: (error as? GeminiLiveError)?.isRecoverable ?? true,
                    generation: generation
                )
            }
        }
    }

    private func performSilentRollover() {
        guard !isTornDown, !didTriggerFallback else { return }
        rolloverPending = false
        connectSocket(useResumptionHandle: latestResumptionHandle != nil)
    }

    private func startSetupTimeout(generation: Int) {
        setupTimeoutTask?.cancel()
        let timeoutMs = max(10, Int((timing.setupTimeoutSeconds * 1_000).rounded()))
        setupTimeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(timeoutMs))
            guard let self, !Task.isCancelled,
                  self.connectionGeneration == generation,
                  !self.isTornDown, !self.isSetupComplete else { return }
            geminiTranscribeLogger.warning("Gemini Transcribe Live setup handshake timed out")
            self.handleSocketClosed(detail: "setup timeout", recoverable: true, generation: generation)
        }
    }

    private func startSessionAgeTimer(generation: Int) {
        sessionAgeTask?.cancel()
        let maxAgeMs = max(10, Int((timing.maxSessionAgeSeconds * 1_000).rounded()))
        sessionAgeTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(maxAgeMs))
            guard let self, !Task.isCancelled,
                  self.connectionGeneration == generation,
                  !self.isTornDown else { return }
            self.rolloverPending = true
            if !self.hasActiveSpeechInProgress {
                self.performSilentRollover()
            }
        }
    }

    private func closeCurrentSocket() {
        isConnecting = false
        isSetupComplete = false
        connectedAtUptime = nil
        hasOpenAudioStream = false
        outboundTask?.cancel()
        outboundTask = nil
        guard let webSocket else { return }
        connectionGeneration &+= 1
        webSocket.onMessage = nil
        webSocket.onClosed = nil
        webSocket.close()
        self.webSocket = nil
    }

    private func cancelConnectionTimers() {
        setupTimeoutTask?.cancel()
        setupTimeoutTask = nil
        sessionAgeTask?.cancel()
        sessionAgeTask = nil
        reconnectTask?.cancel()
        reconnectTask = nil
    }

    // MARK: - Server Event Handling

    private func handleServerData(_ data: Data, generation: Int) {
        let events = GeminiTranscribeWireProtocol.parseServerMessage(data)
        for event in events {
            guard connectionGeneration == generation, !isTornDown, !didTriggerFallback else { return }
            switch event {
            case .setupComplete:
                handleSetupComplete(generation: generation)

            case .interimInputTranscription(let text):
                handleInterimTranscription(text)

            case .inputTranscription(let text, _):
                handleFinalTranscriptionSegment(text)

            case .turnComplete:
                handleTurnComplete()

            case .sessionResumptionUpdate(let handle, let resumable):
                if resumable, let handle, !handle.isEmpty {
                    latestResumptionHandle = handle
                } else if !resumable {
                    latestResumptionHandle = nil
                }

            case .goAway:
                rolloverPending = true

            case .serverError(let code, let status, let message):
                handleServerError(code: code, status: status, message: message, generation: generation)
                return
            }
        }
        if connectionGeneration == generation, rolloverPending, !hasActiveSpeechInProgress {
            performSilentRollover()
        }
    }

    private func handleSetupComplete(generation: Int) {
        setupTimeoutTask?.cancel()
        setupTimeoutTask = nil
        isConnecting = false
        isSetupComplete = true
        hasCompletedInitialSetup = true
        attemptedResumptionOnCurrentConnect = false
        consecutiveReconnectAttempts = 0
        rateLimitRetryCount = 0
        connectedAtUptime = nowProvider()
        startSessionAgeTimer(generation: generation)

        // Drain 1.5s handshake pre-roll in order so initial syllables are never lost.
        if isListening && !isSpeakingGated {
            let bufferedChunks = handshakePreRoll.drainChunks(maxChunkBytes: chunker.chunkByteCount)
            for chunk in bufferedChunks {
                sendAudioChunk(chunk)
            }
        } else {
            handshakePreRoll.clear()
        }
        if awaitingServerFinal {
            requestFinalTranscript(emitEmptyErrorOnTimeout: isStoppingForCommit)
        }
    }

    private func handleInterimTranscription(_ rawText: String) {
        guard isListening, !isSpeakingGated else { return }
        let cleaned = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return }
        interimText = cleaned
        mergeWindowTask?.cancel()
        mergeWindowTask = nil

        let combined = currentCombinedTranscript
        if !combined.isEmpty {
            onPartialTranscript?(combined)
        }
        if !isPushToTalk && !awaitingServerFinal && !isSpeechActive && !combined.isEmpty {
            scheduleSilenceTimer(for: combined, token: utteranceToken)
        }
    }

    private func handleFinalTranscriptionSegment(_ rawText: String) {
        guard isListening || awaitingServerFinal else { return }
        guard !isSpeakingGated else { return }

        let cleaned = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return }
        accumulatedFinal = Self.joinTranscript(accumulatedFinal, cleaned)
        interimText = ""

        if !accumulatedFinal.isEmpty {
            onPartialTranscript?(accumulatedFinal)
        }

        if awaitingServerFinal {
            commitUtteranceOnce(accumulatedFinal, expectedToken: utteranceToken)
            return
        }
        guard !isPushToTalk else { return }

        // Hands-free Path 1: server finalized first, leave time for a continuation.
        silenceTimerTask?.cancel()
        silenceTimerTask = nil
        if !isSpeechActive {
            scheduleServerFinalMergeWindow(token: utteranceToken)
        }
    }

    private func handleTurnComplete() {
        guard awaitingServerFinal else { return }
        if !accumulatedFinal.isEmpty && interimText.isEmpty {
            commitUtteranceOnce(accumulatedFinal, expectedToken: utteranceToken)
        }
    }

    // MARK: - Hybrid VAD Timers & Idempotent Commit

    private var currentCombinedTranscript: String {
        Self.joinTranscript(accumulatedFinal, interimText)
    }

    private func scheduleSilenceTimer(for transcript: String, token: Int) {
        silenceTimerTask?.cancel()
        let silenceSeconds = VoiceSemanticEndpointingPolicy.effectiveSilenceDuration(
            baseSeconds: timing.silenceDurationProvider(transcript),
            patienceFloorSeconds: endpointSilenceFloorSeconds
        )
        let delayMs = max(5, Int((silenceSeconds * 1_000).rounded()))
        silenceTimerTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(delayMs))
            guard let self, !Task.isCancelled,
                  self.isListening, !self.isPushToTalk, !self.awaitingServerFinal, !self.isSpeechActive,
                  self.utteranceToken == token else { return }
            let combined = self.currentCombinedTranscript
            guard !combined.isEmpty else { return }

            // Hands-free Path 2: client silence fires -> send audioStreamEnd + 600ms fallback timer.
            self.awaitingServerFinal = true
            self.mergeWindowTask?.cancel()
            self.mergeWindowTask = nil
            if let trailing = self.chunker.flushRemaining(), self.isSetupComplete {
                self.sendAudioChunk(trailing)
            }
            if self.isSetupComplete {
                self.requestFinalTranscript(emitEmptyErrorOnTimeout: false)
            } else {
                self.commitUtteranceOnce(combined, expectedToken: token)
            }
        }
    }

    private func scheduleServerFinalMergeWindow(token: Int) {
        mergeWindowTask?.cancel()
        let mergeWindowSeconds = VoiceSemanticEndpointingPolicy.effectiveSilenceDuration(
            baseSeconds: timing.serverFinalMergeWindowSeconds,
            patienceFloorSeconds: endpointSilenceFloorSeconds
        )
        let delayMs = max(5, Int((mergeWindowSeconds * 1_000).rounded()))
        mergeWindowTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(delayMs))
            guard let self, !Task.isCancelled,
                  self.isListening, !self.isPushToTalk, !self.awaitingServerFinal, !self.isSpeechActive,
                  self.utteranceToken == token else { return }
            let final = self.accumulatedFinal.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !final.isEmpty else { return }
            self.commitUtteranceOnce(final, expectedToken: token)
        }
    }

    private func scheduleStreamEndFallback(token: Int, emitEmptyErrorOnTimeout: Bool) {
        streamEndFallbackTask?.cancel()
        let delayMs = max(5, Int((timing.audioStreamEndFallbackSeconds * 1_000).rounded()))
        streamEndFallbackTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(delayMs))
            guard let self, !Task.isCancelled,
                  self.awaitingServerFinal,
                  self.utteranceToken == token else { return }
            // Finals carry no utterance ID. An abandoned stream cannot share the next turn's socket.
            self.latestResumptionHandle = nil
            self.rolloverPending = true
            let fallbackText = self.currentCombinedTranscript
            if !fallbackText.isEmpty {
                self.commitUtteranceOnce(fallbackText, expectedToken: token)
            } else {
                self.resetUtteranceAfterNoSpeech()
                self.performSilentRollover()
                if emitEmptyErrorOnTimeout {
                    self.onError?("未识别到清晰语音，请再说一次。")
                }
            }
        }
    }

    private func commitUtteranceOnce(_ rawText: String, expectedToken: Int) {
        guard utteranceToken == expectedToken else { return }
        let finalText = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !finalText.isEmpty else { return }

        // Increment token immediately so no delayed server frame or timer can ever double-commit.
        utteranceToken &+= 1
        isListening = false
        isSpeechActive = false
        awaitingServerFinal = false
        isStoppingForCommit = false
        accumulatedFinal = ""
        interimText = ""
        cancelUtteranceTimers()
        chunker.reset()
        handshakePreRoll.clear()

        onFinalTranscript?(finalText)

        if rolloverPending || isConnectionPastMaxAge {
            performSilentRollover()
        }
    }

    private func resetUtteranceAfterNoSpeech() {
        utteranceToken &+= 1
        isListening = false
        isSpeechActive = false
        awaitingServerFinal = false
        isStoppingForCommit = false
        accumulatedFinal = ""
        interimText = ""
        cancelUtteranceTimers()
        chunker.reset()
    }

    private func cancelUtteranceTimers() {
        silenceTimerTask?.cancel()
        silenceTimerTask = nil
        mergeWindowTask?.cancel()
        mergeWindowTask = nil
        streamEndFallbackTask?.cancel()
        streamEndFallbackTask = nil
    }

    // MARK: - Outbound Frames

    private func sendAudioChunk(_ pcm16kData: Data) {
        guard !pcm16kData.isEmpty, isSetupComplete else { return }
        hasOpenAudioStream = true
        enqueueFrame(GeminiTranscribeWireProtocol.buildRealtimeAudioMessage(pcm16kData: pcm16kData))
    }

    private func requestFinalTranscript(emitEmptyErrorOnTimeout: Bool) {
        let token = utteranceToken
        sendAudioStreamEnd { [weak self] in
            guard let self, self.utteranceToken == token, self.awaitingServerFinal else { return }
            self.scheduleStreamEndFallback(token: token, emitEmptyErrorOnTimeout: emitEmptyErrorOnTimeout)
        }
    }

    private func sendAudioStreamEnd(onSent: (() -> Void)? = nil) {
        hasOpenAudioStream = false
        enqueueFrame(GeminiTranscribeWireProtocol.buildAudioStreamEndMessage(), onSent: onSent)
    }

    private func enqueueFrame(_ frame: [String: Any], onSent: (() -> Void)? = nil) {
        guard isSetupComplete, let socket = webSocket else { return }
        let generation = connectionGeneration
        let previous = outboundTask
        outboundTask = Task { @MainActor [weak self, weak socket] in
            await previous?.value
            guard let self, let socket, self.connectionGeneration == generation, !Task.isCancelled else { return }
            do {
                try await socket.send(jsonObject: frame)
                guard self.connectionGeneration == generation else { return }
                onSent?()
            } catch {
                guard self.connectionGeneration == generation, !self.isTornDown else { return }
                self.handleSocketClosed(
                    detail: error.localizedDescription,
                    recoverable: (error as? GeminiLiveError)?.isRecoverable ?? true,
                    generation: generation
                )
            }
        }
    }

    // MARK: - Error Classification, Reconnect & Fallback

    private func handleServerError(code: Int?, status: String?, message: String, generation: Int) {
        guard connectionGeneration == generation else { return }
        let disposition = GeminiTranscribeWireProtocol.classifyError(
            code: code,
            status: status,
            detail: message,
            isInitialConnection: !hasCompletedInitialSetup
        )
        // If resumption handle was rejected during rollover/reconnect (anything except invalid API key),
        // retry once cleanly without a handle.
        if !isSetupComplete && attemptedResumptionOnCurrentConnect {
            let isInvalidKey: Bool
            if case .unrecoverableFallback(let notice) = disposition,
               notice == GeminiTranscribeWireProtocol.invalidKeyNotice {
                isInvalidKey = true
            } else {
                isInvalidKey = false
            }
            if !isInvalidKey {
                latestResumptionHandle = nil
                attemptedResumptionOnCurrentConnect = false
                connectSocket(useResumptionHandle: false)
                return
            }
        }

        applyErrorDisposition(disposition)
    }

    private func handleSocketClosed(detail: String, recoverable: Bool, generation: Int) {
        guard connectionGeneration == generation else { return }
        setupTimeoutTask?.cancel()
        setupTimeoutTask = nil
        sessionAgeTask?.cancel()
        sessionAgeTask = nil

        let wasResumingBeforeSetup = !isSetupComplete && attemptedResumptionOnCurrentConnect
        closeCurrentSocket()

        let disposition = GeminiTranscribeWireProtocol.classifyError(
            code: nil,
            status: nil,
            detail: detail,
            isInitialConnection: !hasCompletedInitialSetup
        )

        if !recoverable {
            switch disposition {
            case .unrecoverableFallback(let notice):
                triggerFallbackToSystem(notice: notice)
            case .limitedRetryThenFallback(_, let notice):
                triggerFallbackToSystem(notice: notice)
            case .recoverableReconnect:
                triggerFallbackToSystem(notice: GeminiTranscribeWireProtocol.invalidKeyNotice)
            }
            return
        }

        if wasResumingBeforeSetup {
            latestResumptionHandle = nil
            attemptedResumptionOnCurrentConnect = false
            connectSocket(useResumptionHandle: false)
            return
        }

        applyErrorDisposition(disposition)
    }

    private func applyErrorDisposition(_ disposition: GeminiTranscribeErrorDisposition) {
        switch disposition {
        case .unrecoverableFallback(let notice):
            triggerFallbackToSystem(notice: notice)

        case .limitedRetryThenFallback(let maxRetries, let notice):
            guard rateLimitRetryCount < maxRetries else {
                triggerFallbackToSystem(notice: notice)
                return
            }
            rateLimitRetryCount += 1
            let delay = timing.reconnectBackoffSeconds.first ?? 1.0
            scheduleReconnect(after: delay)

        case .recoverableReconnect(let notice):
            guard consecutiveReconnectAttempts < timing.reconnectBackoffSeconds.count else {
                triggerFallbackToSystem(notice: notice)
                return
            }
            let delay = timing.reconnectBackoffSeconds[consecutiveReconnectAttempts]
            consecutiveReconnectAttempts += 1
            scheduleReconnect(after: delay)
        }
    }

    private func scheduleReconnect(after delaySeconds: TimeInterval) {
        closeCurrentSocket()
        reconnectTask?.cancel()
        let delayMs = max(5, Int((delaySeconds * 1_000).rounded()))
        let generation = connectionGeneration
        reconnectTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(delayMs))
            guard let self, !Task.isCancelled,
                  self.connectionGeneration == generation,
                  !self.isTornDown, !self.didTriggerFallback else { return }
            self.reconnectTask = nil
            self.connectSocket(useResumptionHandle: self.latestResumptionHandle != nil)
        }
    }

    private func triggerFallbackToSystem(notice: String) {
        guard !didTriggerFallback else { return }
        didTriggerFallback = true
        let pendingPartial = currentCombinedTranscript
        cancelUtteranceTimers()
        cancelConnectionTimers()
        closeCurrentSocket()
        isListening = false
        isSpeakingGated = false
        awaitingServerFinal = false
        isStoppingForCommit = false
        accumulatedFinal = ""
        interimText = ""
        chunker.reset()
        handshakePreRoll.clear()
        bargeInPreRoll.clear()

        if !pendingPartial.isEmpty {
            onPartialTranscript?(pendingPartial)
        }
        onFallbackToSystemRequested?(notice)
    }
}
