import Foundation

struct CloudTTSAudioChunk: Sendable {
    let data: Data
    let formatHint: String
}

enum CloudTTSError: LocalizedError, Equatable, Sendable {
    case missingApiKey(providerName: String)
    case invalidURL(String)
    case httpError(statusCode: Int, message: String)
    case invalidResponse(String)
    case emptyAudio

    var errorDescription: String? {
        switch self {
        case .missingApiKey(let providerName):
            return "\(providerName) 尚未配置 API Key"
        case .invalidURL(let url):
            return "语音服务地址无效：\(url)"
        case .httpError(let statusCode, let message):
            return message.isEmpty ? "语音合成请求失败（HTTP \(statusCode)）" : "语音合成失败（\(statusCode)）：\(message)"
        case .invalidResponse(let detail):
            return "语音合成返回格式异常：\(detail)"
        case .emptyAudio:
            return "语音合成返回了空音频"
        }
    }
}

protocol CloudTTSSynthesizing: Sendable {
    func synthesize(
        text: String,
        profile: TtsEngineProfile,
        apiKey: String?,
        resolvedBaseUrl: String
    ) async throws -> CloudTTSAudioChunk
}

/// Native `URLSession`-based cloud TTS client supporting:
/// - OpenAI-compatible `/v1/audio/speech` (`gpt-4o-mini-tts` + `instructions` / `tts-1`)
/// - MiniMax Speech T2A v2 (`/v1/t2a_v2`, `speech-2.6-turbo` / `speech-2.8-hd`)
/// - CosyVoice via SiliconFlow's OpenAI-compatible API or DashScope's native HTTPS API
final class CloudTTSClient: CloudTTSSynthesizing, @unchecked Sendable {
    private let session: URLSession
    private let requestTimeout: TimeInterval

    init(session: URLSession = .shared, requestTimeout: TimeInterval = 18) {
        self.session = session
        self.requestTimeout = requestTimeout
    }

    func synthesize(
        text: String,
        profile: TtsEngineProfile,
        apiKey: String?,
        resolvedBaseUrl: String
    ) async throws -> CloudTTSAudioChunk {
        let trimmedText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedText.isEmpty else { throw CloudTTSError.emptyAudio }

        let trimmedKey = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmedKey.isEmpty else {
            throw CloudTTSError.missingApiKey(providerName: profile.name.isEmpty ? profile.provider.displayName : profile.name)
        }

        switch profile.provider {
        case .system:
            throw CloudTTSError.invalidResponse("系统 TTS 应直接走本机 AVSpeechSynthesizer")
        case .cosyvoice:
            if let url = Self.buildDashScopeSpeechEndpoint(baseUrl: resolvedBaseUrl) {
                return try await synthesizeDashScope(text: trimmedText, profile: profile, apiKey: trimmedKey, url: url)
            }
            fallthrough
        case .openaiCompatible:
            return try await synthesizeOpenAICompatible(
                text: trimmedText,
                profile: profile,
                apiKey: trimmedKey,
                baseUrl: resolvedBaseUrl
            )
        case .minimax:
            return try await synthesizeMiniMax(
                text: trimmedText,
                profile: profile,
                apiKey: trimmedKey,
                baseUrl: resolvedBaseUrl
            )
        }
    }

    static func buildDashScopeSpeechEndpoint(baseUrl: String) -> URL? {
        guard let base = httpEndpoint(baseUrl: baseUrl, appending: ""),
              var components = URLComponents(url: base, resolvingAgainstBaseURL: false),
              components.scheme == "https",
              let host = components.host?.lowercased(),
              host == "dashscope.aliyuncs.com" || host.hasSuffix(".cn-beijing.maas.aliyuncs.com") else { return nil }
        components.path = "/api/v1/services/audio/tts/SpeechSynthesizer"
        return components.url
    }

    private func synthesizeDashScope(text: String, profile: TtsEngineProfile, apiKey: String, url: URL) async throws -> CloudTTSAudioChunk {
        var request = URLRequest(url: url, timeoutInterval: requestTimeout)
        request.httpMethod = "POST"
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let model = profile.model.isEmpty || profile.model == TtsProviderKind.cosyvoice.defaultModel ? "cosyvoice-v2" : profile.model
        let voice = profile.voiceId.isEmpty || profile.voiceId.hasPrefix("FunAudioLLM/")
            ? (model == "cosyvoice-v2" ? "longxiaochun_v2" : "longanyang")
            : profile.voiceId
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "model": model,
            "input": ["text": text, "voice": voice, "format": "mp3", "rate": profile.clampedSpeed]
        ])
        let (data, response) = try await session.data(for: request)
        try validateHTTPResponse(response, data: data, apiKey: apiKey)
        let root = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let output = root?["output"] as? [String: Any]
        let audio = output?["audio"] as? [String: Any]
        guard let rawURL = audio?["url"] as? String,
              var components = URLComponents(string: rawURL),
              let host = components.host, !host.isEmpty else {
            let detail = extractServerErrorMessage(from: data).replacingOccurrences(of: apiKey, with: "••••")
            throw CloudTTSError.invalidResponse(detail.isEmpty ? "CosyVoice 未返回音频链接" : detail)
        }
        // DashScope can return an HTTP signed OSS link. Fetch the same object over HTTPS.
        if components.scheme == "http" && host.hasSuffix(".aliyuncs.com") { components.scheme = "https" }
        guard components.scheme == "https", let audioURL = components.url else {
            throw CloudTTSError.invalidResponse("CosyVoice 音频链接无效")
        }
        let (bytes, audioResponse) = try await session.data(for: URLRequest(url: audioURL, timeoutInterval: requestTimeout))
        try validateHTTPResponse(audioResponse, data: bytes, apiKey: apiKey)
        guard !bytes.isEmpty else { throw CloudTTSError.emptyAudio }
        return CloudTTSAudioChunk(data: bytes, formatHint: "mp3")
    }

    // MARK: - OpenAI Compatible & CosyVoice (/audio/speech)

    static func buildOpenAISpeechEndpoint(baseUrl: String) -> URL? {
        httpEndpoint(baseUrl: baseUrl, appending: "/audio/speech")
    }

    static func httpEndpoint(baseUrl: String, appending suffix: String) -> URL? {
        guard var components = URLComponents(string: baseUrl.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = components.scheme?.lowercased(), scheme == "https" || scheme == "http",
              let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil, components.fragment == nil else { return nil }
        var path = components.percentEncodedPath
        while path.hasSuffix("/") { path.removeLast() }
        if !path.hasSuffix(suffix) {
            if path.isEmpty, ["api.openai.com", "api.minimax.io", "api.minimaxi.com", "api.siliconflow.cn"].contains(host.lowercased()) {
                path = "/v1"
            }
            path += suffix
        }
        components.percentEncodedPath = path
        return components.url
    }

    private func synthesizeOpenAICompatible(
        text: String,
        profile: TtsEngineProfile,
        apiKey: String,
        baseUrl: String
    ) async throws -> CloudTTSAudioChunk {
        guard let url = Self.buildOpenAISpeechEndpoint(baseUrl: baseUrl) else {
            throw CloudTTSError.invalidURL(baseUrl)
        }
        var request = URLRequest(url: url, timeoutInterval: requestTimeout)
        request.httpMethod = "POST"
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        let model = profile.model.isEmpty ? profile.provider.defaultModel : profile.model
        var body: [String: Any] = [
            "model": model,
            "input": text,
            "voice": profile.voiceId.isEmpty ? profile.provider.defaultVoiceId : profile.voiceId,
            "speed": profile.clampedSpeed,
            "response_format": "mp3"
        ]
        let instructions = profile.instructions.trimmingCharacters(in: .whitespacesAndNewlines)
        if profile.provider == .openaiCompatible, !instructions.isEmpty, model != "tts-1", model != "tts-1-hd" {
            body["instructions"] = instructions
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await session.data(for: request)
        try validateHTTPResponse(response, data: data, apiKey: apiKey)
        guard !data.isEmpty else { throw CloudTTSError.emptyAudio }
        return CloudTTSAudioChunk(data: data, formatHint: "mp3")
    }

    // MARK: - MiniMax Speech T2A v2 (/t2a_v2)

    static func buildMiniMaxEndpoint(baseUrl: String, groupId: String?) -> URL? {
        guard let endpoint = httpEndpoint(baseUrl: baseUrl, appending: "/t2a_v2"),
              var components = URLComponents(url: endpoint, resolvingAgainstBaseURL: false) else { return nil }
        if let groupId = groupId?.trimmingCharacters(in: .whitespacesAndNewlines), !groupId.isEmpty {
            var items = components.queryItems ?? []
            if !items.contains(where: { $0.name == "GroupId" }) {
                items.append(URLQueryItem(name: "GroupId", value: groupId))
                components.queryItems = items
            }
        }
        return components.url
    }

    private func synthesizeMiniMax(
        text: String,
        profile: TtsEngineProfile,
        apiKey: String,
        baseUrl: String
    ) async throws -> CloudTTSAudioChunk {
        guard let url = Self.buildMiniMaxEndpoint(baseUrl: baseUrl, groupId: profile.groupId) else {
            throw CloudTTSError.invalidURL(baseUrl)
        }
        var request = URLRequest(url: url, timeoutInterval: requestTimeout)
        request.httpMethod = "POST"
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: Self.miniMaxRequestBody(text: text, profile: profile))

        let (data, response) = try await session.data(for: request)
        try validateHTTPResponse(response, data: data, apiKey: apiKey)

        // Some OpenAI-style MiniMax proxies return raw audio bytes directly.
        if let http = response as? HTTPURLResponse,
           let contentType = http.value(forHTTPHeaderField: "Content-Type")?.lowercased(),
           contentType.contains("audio/") || contentType.contains("application/octet-stream") {
            guard !data.isEmpty else { throw CloudTTSError.emptyAudio }
            return CloudTTSAudioChunk(data: data, formatHint: "mp3")
        }

        let audioBytes = try Self.decodeMiniMaxT2AResponse(data, apiKey: apiKey)
        return CloudTTSAudioChunk(data: audioBytes, formatHint: "mp3")
    }

    static func miniMaxRequestBody(text: String, profile: TtsEngineProfile) -> [String: Any] {
        var voiceSetting: [String: Any] = [
            "voice_id": profile.voiceId.isEmpty ? profile.provider.defaultVoiceId : profile.voiceId,
            "speed": profile.clampedSpeed,
            "vol": 1.0,
            "pitch": 0
        ]
        let emotion = profile.instructions.trimmingCharacters(in: .whitespacesAndNewlines)
        if !emotion.isEmpty, ["happy", "sad", "angry", "fearful", "disgusted", "surprised", "neutral"].contains(emotion.lowercased()) {
            voiceSetting["emotion"] = emotion.lowercased()
        }

        var body: [String: Any] = [
            "model": profile.model.isEmpty ? profile.provider.defaultModel : profile.model,
            "text": text,
            "stream": false,
            "output_format": "hex",
            "voice_setting": voiceSetting,
            "audio_setting": [
                "sample_rate": 32000,
                "bitrate": 128000,
                "format": "mp3",
                "channel": 1
            ]
        ]
        if let rules = profile.miniMaxPronunciationRules, !rules.isEmpty {
            body["pronunciation_dict"] = ["tone": rules]
        }
        return body
    }

    static func decodeMiniMaxT2AResponse(_ data: Data, apiKey: String? = nil) throws -> Data {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw CloudTTSError.invalidResponse("无法解析 MiniMax 响应 JSON")
        }
        if let baseResp = root["base_resp"] as? [String: Any],
           let code = baseResp["status_code"] as? Int, code != 0 {
            let msg = (baseResp["status_msg"] as? String) ?? "MiniMax 返回错误码 \(code)"
            throw CloudTTSError.httpError(statusCode: code, message: apiKey.map { msg.replacingOccurrences(of: $0, with: "••••") } ?? msg)
        }
        guard let dataObj = root["data"] as? [String: Any],
              let hexAudio = dataObj["audio"] as? String,
              !hexAudio.isEmpty else {
            throw CloudTTSError.emptyAudio
        }
        guard let decoded = decodeHexString(hexAudio), !decoded.isEmpty else {
            throw CloudTTSError.invalidResponse("MiniMax 音频 hex 解码失败")
        }
        return decoded
    }

    static func decodeHexString(_ hex: String) -> Data? {
        let cleaned = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        guard cleaned.count >= 2, cleaned.count % 2 == 0 else { return nil }
        var bytes = Data()
        bytes.reserveCapacity(cleaned.count / 2)
        var idx = cleaned.startIndex
        while idx < cleaned.endIndex {
            let nextIdx = cleaned.index(idx, offsetBy: 2)
            guard let byte = UInt8(cleaned[idx..<nextIdx], radix: 16) else { return nil }
            bytes.append(byte)
            idx = nextIdx
        }
        return bytes
    }

    private func validateHTTPResponse(_ response: URLResponse, data: Data, apiKey: String) throws {
        guard let http = response as? HTTPURLResponse else {
            throw CloudTTSError.invalidResponse("非 HTTP 响应")
        }
        guard (200...299).contains(http.statusCode) else {
            let message = extractServerErrorMessage(from: data).replacingOccurrences(of: apiKey, with: "••••")
            throw CloudTTSError.httpError(statusCode: http.statusCode, message: message)
        }
    }

    private func extractServerErrorMessage(from data: Data) -> String {
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let errorObj = json["error"] as? [String: Any], let msg = errorObj["message"] as? String {
                return msg
            }
            if let baseResp = json["base_resp"] as? [String: Any], let msg = baseResp["status_msg"] as? String {
                return msg
            }
            if let msg = json["message"] as? String {
                return msg
            }
        }
        let text = String(data: data.prefix(200), encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return text
    }
}

import AVFoundation
import CryptoKit
import NaturalLanguage
import os
@preconcurrency import Shared

struct DialogueVoiceMessage: Codable, Equatable, Sendable {
    let version: String
    let transcript: String
    let estimatedDurationSeconds: Double?
    let maxDurationSeconds: Int
    let audioAttachmentId: String?
    let pureVoice: Bool?

    var supported: Bool {
        version == "voice-msg-v1" && maxDurationSeconds == 60 &&
        !transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

struct VoiceClip: Equatable, Sendable {
    let url: URL
    let seconds: Int
    let transcript: String

    func part() throws -> UIMessagePart.Audio {
        let metadata: [String: Any] = ["kind": "voice_message", "durationSeconds": seconds, "transcript": transcript]
        let mime = url.pathExtension.lowercased() == "caf" ? "audio/x-caf" : "audio/mpeg"
        let record: [String: Any] = ["type": "audio", "url": url.absoluteString, "fileName": url.lastPathComponent,
                                     "mime": mime, "metadata": metadata]
        let json = try JSONSerialization.data(withJSONObject: [record])
        guard let audio = try IosToolOutputJsonBridge.shared.decode(json: String(decoding: json, as: UTF8.self)).first as? UIMessagePart.Audio
        else { throw CloudTTSError.emptyAudio }
        return audio
    }

    init(url: URL, seconds: Int, transcript: String) {
        self.url = url
        self.seconds = seconds
        self.transcript = transcript
    }

    init?(_ audio: UIMessagePart.Audio) {
        let bridge = IosToolOutputJsonBridge.shared
        guard bridge.metadataString(part: audio, key: "kind") == "voice_message",
              let text = bridge.metadataString(part: audio, key: "transcript"),
              let duration = bridge.metadataString(part: audio, key: "durationSeconds").flatMap(Int.init),
              (1...60).contains(duration), let url = URL(string: audio.url) else { return nil }
        self.init(url: url, seconds: duration, transcript: text)
    }

    var historyPart: UIMessagePart.Text {
        UIMessagePart.Text(text: "[语音消息 \(seconds)s] \(transcript)", metadata: nil)
    }

    static func history(_ message: UIMessage) -> UIMessage {
        guard message.role == .assistant else { return message }
        var changed = false
        let parts = message.parts.map { part -> UIMessagePart in
            guard let audio = part as? UIMessagePart.Audio, let clip = VoiceClip(audio) else { return part }
            changed = true
            return clip.historyPart
        }
        guard changed else { return message }
        return UIMessage(id: message.id, role: message.role, parts: parts, annotations: message.annotations,
                         createdAt: message.createdAt, finishedAt: message.finishedAt, modelId: message.modelId,
                         usage: message.usage, translation: message.translation)
    }
}

enum VoiceMessageTool {
    static let name = "send_voice_message"
    static var declaration: Tool {
        let base = IosToolExposureBridgeKt.createDynamicWorkflowToolDeclaration(
            toolId: name, version: "1",
            description: "想亲口叫一声、哄一哄、提醒或传达情绪，说话更自然时，发一条不超过60秒的语音。口语化，自然停顿，不念 Markdown、列表或代码。查资料、长文用文字。需要补充可随本轮写短句，发出后按用户设置自动播放，无需再调用播放工具。重播已有语音请用 media_playback 的 play 和 media_type=voice，不要重复发送。",
            inputsJson: #"{"type":"object","properties":{"text":{"type":"string"}},"required":["text"]}"#, effectClass: "sideEffect")
        return Tool(name: base.name, description: base.description_, parameters: base.parameters,
                    systemPrompt: base.systemPrompt, needsApproval: false, allowsAutoApproval: true,
                    mandatoryApproval: false, execute: base.execute)
    }

    enum Failure: Error { case tooLong, unavailable }
    static func check(_ text: String, speed: Double) throws {
        guard !text.isEmpty else { throw Failure.unavailable }
        guard Double(text.count) <= 240 * speed else { throw Failure.tooLong }
    }

    static func duration(_ value: Double) throws -> Int {
        guard value.isFinite, value > 0 else { throw Failure.unavailable }
        guard value <= 60 else { throw Failure.tooLong }
        return Int(ceil(value))
    }

    @MainActor static func execute(_ input: String, store: IOSSharedSettingsStore) async -> IOSAgentToolOutcome {
        struct Request: Decodable { let text: String }
        do {
            let request = try JSONDecoder().decode(Request.self, from: Data(input.utf8))
            let text = request.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let clip = try await resolve(text, store: store)
            try Task.checkCancellation()
            return .filledParts([try clip.part()])
        } catch Failure.tooLong {
            return .filled(#"{"error":"语音超过60秒，请精简后再发。"}"#)
        } catch {
            return .filled(#"{"error":"朗读服务未配置或语音合成失败，请改用文字回复。"}"#)
        }
    }

    @MainActor private static var pending: [String: Task<VoiceClip, Error>] = [:]

    @MainActor static func resolve(_ text: String, store: IOSSharedSettingsStore?, eventID: String? = nil,
                                   attachment: String? = nil, gateway: MacGatewayStore = .shared,
                                   persistLocally: Bool = false) async throws -> VoiceClip {
        let key = eventID.map { event in
            gateway.connection.map { "\($0.gatewayId):\($0.deviceId):\(event)" } ?? event
        } ?? UUID().uuidString
        if let task = pending[key] { return try await task.value }
        let task = Task {
            let root = eventID == nil || persistLocally ? URL.applicationSupportDirectory : URL.cachesDirectory
            let url = root.appending(path: "Attachments/Voice").appending(path: cacheName(key))
            let systemURL = url.deletingPathExtension().appendingPathExtension("caf")
            if eventID != nil, let cached = try? await read(url, text: text) { return cached }
            if eventID != nil, attachment == nil, let cached = try? await read(systemURL, text: text) { return cached }
            let bytes: Data
            if let attachment {
                guard let client = gateway.client else { throw Failure.unavailable }
                let item = try await client.getRelayItem(id: attachment)
                guard gateway.client === client, item.id == attachment, let raw = item.dataBase64, let data = Data(base64Encoded: raw),
                      data.count <= MacGatewayClient.relayMaxDecodedBytes else { throw Failure.unavailable }
                bytes = data
            } else {
                guard let store else { throw Failure.unavailable }
                let profile = store.activeTtsProfile()
                try check(text, speed: profile.clampedSpeed)
                if profile.provider == .system {
                    #if os(iOS)
                    let language = IOSTTSPlayer.resolvedAppLanguageCode()
                    let rate = IOSTTSPlayer.avSpeechRate(forMultiplier: profile.clampedSpeed)
                    let voiceID: String? = nil
                    #else
                    guard eventID != nil else { throw Failure.unavailable }
                    let language = DesktopSpeechPlayer.resolvedAppLanguageCode()
                    let rate = Float(store.speechRate)
                    let voiceID = store.speechVoiceIdentifier.isEmpty ? nil : store.speechVoiceIdentifier
                    #endif
                    return try await systemClip(text, at: systemURL, language: language, voiceID: voiceID, rate: rate)
                }
                bytes = try await CloudTTSClient().synthesize(text: text, profile: profile,
                    apiKey: store.resolvedTtsApiKey(for: profile), resolvedBaseUrl: store.resolvedTtsBaseUrl(for: profile)).data
            }
            return try await read(url, text: text, saving: bytes)
        }
        pending[key] = task
        defer { pending[key] = nil }
        return try await task.value
    }

    static func cacheName(_ key: String) -> String {
        SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined() + ".mp3"
    }

    // Cloud voice events may carry only a transcript. Render it locally without starting playback.
    private static func systemClip(_ text: String, at url: URL, language: String, voiceID: String?, rate: Float) async throws -> VoiceClip {
        let temporary = URL.temporaryDirectory.appending(path: "\(UUID()).caf")
        defer { try? FileManager.default.removeItem(at: temporary) }
        let synthesizer = AVSpeechSynthesizer()
        defer { withExtendedLifetime(synthesizer) {} }
        let utterance = AVSpeechUtterance(string: text)
        let preferred = voiceID.flatMap { AVSpeechSynthesisVoice(identifier: $0) } ?? AVSpeechSynthesisVoice(language: language)
        // A system voice with a different script can return a nearly silent, valid audio file.
        if let detected = NLLanguageRecognizer.dominantLanguage(for: text)?.rawValue,
           preferred?.language.split(separator: "-").first != detected.split(separator: "-").first {
            utterance.voice = AVSpeechSynthesisVoice(language: detected)
        } else {
            utterance.voice = preferred
        }
        guard utterance.voice != nil else { throw Failure.unavailable }
        utterance.rate = rate
        let writer = OSAllocatedUnfairLock(uncheckedState: (file: Optional<AVAudioFile>.none, finished: false))
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            synthesizer.write(utterance) { @Sendable buffer in
                writer.withLockUnchecked { state in
                    guard !state.finished else { return }
                    do {
                        guard let pcm = buffer as? AVAudioPCMBuffer else { throw Failure.unavailable }
                        // AVSpeechSynthesizer sends an empty or one-frame end marker.
                        if pcm.frameLength > 1 {
                            if state.file == nil {
                                state.file = try AVAudioFile(forWriting: temporary, settings: pcm.format.settings,
                                    commonFormat: pcm.format.commonFormat, interleaved: pcm.format.isInterleaved)
                            }
                            try state.file?.write(from: pcm)
                            return
                        }
                        guard state.file != nil else { throw Failure.unavailable }
                        state.file = nil
                        state.finished = true
                        continuation.resume()
                    } catch {
                        state.file = nil
                        state.finished = true
                        continuation.resume(throwing: error)
                    }
                }
            }
        }
        return try await read(url, text: text, saving: Data(contentsOf: temporary, options: .mappedIfSafe))
    }

    static func read(_ url: URL, text: String, saving bytes: Data? = nil) async throws -> VoiceClip {
        if let bytes {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try bytes.write(to: url, options: .atomic)
        }
        do {
            let asset = AVURLAsset(url: url)
            guard try await !asset.loadTracks(withMediaType: .audio).isEmpty else { throw Failure.unavailable }
            let seconds = try await duration(asset.load(.duration).seconds)
            return VoiceClip(url: url, seconds: seconds, transcript: text)
        } catch {
            if bytes != nil { try? FileManager.default.removeItem(at: url) }
            throw error
        }
    }
}
