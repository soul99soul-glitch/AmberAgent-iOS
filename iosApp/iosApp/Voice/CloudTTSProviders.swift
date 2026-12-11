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
