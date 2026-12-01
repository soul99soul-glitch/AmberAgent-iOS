import Foundation

/// Errors raised by the pure-Swift Codex Realtime v3 signaling and Sideband client on macOS.
/// Never embeds raw OAuth bearer tokens in any error description.
enum CodexRealtimeError: LocalizedError, Equatable, Sendable {
    case notSignedIn
    case missingAccountId
    case invalidURL(String)
    case invalidLocationHeader(String?)
    case invalidAnswerSDP
    case httpFailure(statusCode: Int, message: String)
    case sidebandConnectFailed(statusCode: Int?, message: String)
    case sidebandNotConnected
    case webRTCFailure(String)
    case serverError(code: String?, message: String)

    var errorDescription: String? {
        switch self {
        case .notSignedIn:
            return "尚未登录 ChatGPT 语音通道（Codex），请在「设置 → 语音与朗读」中授权 ChatGPT 语音通道，或切回全能模式。"
        case .missingAccountId:
            return "当前 ChatGPT 语音凭证缺少有效的 ChatGPT-Account-Id，请在「设置 → 语音与朗读」重新登录 ChatGPT 语音通道。"
        case .invalidURL(let detail):
            return "实时语音地址无效：\(detail)"
        case .invalidLocationHeader:
            return "实时语音建连响应缺少有效的通话标识（Location），请稍后重试。"
        case .invalidAnswerSDP:
            return "实时语音建连未返回有效的媒体协商内容（SDP），请稍后重试。"
        case .httpFailure(let statusCode, let message):
            if statusCode == 401 || statusCode == 403 {
                return "ChatGPT / Codex 登录已失效或当前账号暂不支持极速语音（HTTP \(statusCode)），请在「设置 → 语音与朗读」重新登录或切回全能模式。"
            }
            return message.isEmpty ? "实时语音建连失败（HTTP \(statusCode)）。" : "实时语音建连失败（HTTP \(statusCode)）：\(message)"
        case .sidebandConnectFailed(let statusCode, let message):
            if let statusCode {
                return message.isEmpty ? "实时语音控制通道连接失败（HTTP \(statusCode)）。" : "实时语音控制通道连接失败（HTTP \(statusCode)）：\(message)"
            }
            return message.isEmpty ? "实时语音控制通道连接失败，请检查网络后重试。" : "实时语音控制通道连接失败：\(message)"
        case .sidebandNotConnected:
            return "实时语音控制通道尚未连接。"
        case .webRTCFailure(let reason):
            return "实时语音网络通道建立失败：\(reason)"
        case .serverError(_, let message):
            return message.isEmpty ? "实时语音服务端返回错误。" : message
        }
    }

    /// True when the error is worth retrying via direct WebRTC (bypassing VPN/loopback adapters).
    var shouldRetryDirectWebRTC: Bool {
        switch self {
        case .webRTCFailure:
            return true
        case .notSignedIn, .missingAccountId, .invalidURL, .invalidLocationHeader, .invalidAnswerSDP,
             .httpFailure, .sidebandConnectFailed, .sidebandNotConnected, .serverError:
            return false
        }
    }
}

/// Constants matching Codex Realtime v3 (`quicksilver=v2` + Frameless Bidi) verified wire protocol.
enum CodexRealtimeConstants {
    static let defaultCodexBaseURL = URL(string: "https://chatgpt.com/backend-api/codex")!
    static let defaultModel = "gpt-live-1.1-codex"
    static let alphaHeaderName = "OpenAI-Alpha"
    static let alphaHeaderValue = "quicksilver=v2"
    static let originatorHeaderValue = "codex_cli_rs"
    static let sidebandBaseURL = "wss://api.openai.com/v1/live"
    static let sideband404RetryDelaysMs: [Int] = [100, 300, 800]
    static let maxContextChunkBytes = 500
    static let createCallTimeoutSeconds: TimeInterval = 20
}

/// Validated OAuth credentials resolved from `IOSCodexOAuthClient` / `IOSCodexAuthStore`.
struct CodexRealtimeCredentials: Equatable, Sendable {
    let accessToken: String
    let accountId: String
    let providerId: String
}

/// Initial conversation turn passed in `session.initial_items` when starting a realtime call.
struct CodexRealtimeInitialItem: Equatable, Sendable {
    enum Role: String, Equatable, Sendable {
        case user
        case assistant
    }

    let role: Role
    let text: String

    func jsonObject() -> [String: Any] {
        let contentType = role == .assistant ? "output_text" : "input_text"
        return [
            "type": "message",
            "role": role.rawValue,
            "content": [
                [
                    "type": contentType,
                    "text": text
                ]
            ]
        ]
    }
}

/// Result of Step 1 (`POST realtime/calls`).
struct CodexRealtimeCallCreationResult: Equatable, Sendable {
    let callId: String
    let answerSDP: String
    let sessionId: String
    let credentials: CodexRealtimeCredentials
}

enum CodexRealtimeContextAppendChannel: String, Equatable, Sendable {
    case speakable
    case commentary
}

/// Maps raw English Codex Realtime server error codes/messages into concise user-facing Chinese.
enum CodexRealtimeErrorLocalizer {
    static func localizeServerError(code: String?, rawMessage: String?) -> String {
        let normalizedCode = (code ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let raw = (rawMessage ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let lowered = raw.lowercased()

        if normalizedCode.contains("rate_limit") || lowered.contains("rate limit") || lowered.contains("too many requests") {
            return "实时语音请求过于频繁，请稍后再试。"
        }
        if normalizedCode.contains("quota") || lowered.contains("quota") {
            return "当前账号实时语音额度不足，请稍后重试或切回全能模式。"
        }
        if normalizedCode.contains("auth") || lowered.contains("unauthorized") || lowered.contains("authentication") {
            return "ChatGPT 语音通道登录已失效，请前往设置重新登录。"
        }
        if lowered.contains("invalid value") || lowered.contains("supported values")
            || lowered.contains("unknown_parameter") || lowered.contains("missing required")
            || normalizedCode.contains("invalid_request") {
            return "实时语音服务未接受这次请求，请重试。"
        }
        if lowered.contains("session") && (lowered.contains("expired") || lowered.contains("closed") || lowered.contains("not found")) {
            return "当前语音会话已失效，请挂断后重新拨打。"
        }
        if lowered.contains("timeout") || lowered.contains("timed out") {
            return "实时语音响应超时，请稍后再试。"
        }
        if !raw.isEmpty, containsCJK(raw), !lowered.contains("invalid value") {
            return String(raw.prefix(120))
        }
        return "实时语音服务暂时异常，请稍后再试。"
    }

    private static func containsCJK(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            (0x4E00...0x9FFF).contains(scalar.value)
        }
    }
}

/// Server-to-client Frameless Bidi events (7 supported types).
enum CodexRealtimeServerEvent: Equatable, Sendable {
    enum TurnRole: String, Equatable, Sendable {
        case user
        case assistant
        case unknown
    }

    case sessionStarted(sessionId: String?)
    case sessionUpdated(sessionId: String?)
    case inputTranscriptAdded(itemId: String?, text: String)
    case outputTranscriptAdded(itemId: String?, text: String)
    case turnDone(role: TurnRole, transcript: String, itemId: String?)
    case delegationCreated(itemId: String, target: String, prompt: String)
    case error(code: String?, message: String)
    case unknown(type: String)
}

// MARK: - UTF-8 Safe 500-Byte Character-Boundary Chunker

enum CodexRealtimeTextChunker {
    /// Splits `text` into valid UTF-8 chunks where each chunk is at most `maxBytes` bytes,
    /// strictly aligned to Swift `Character` (extended grapheme cluster) boundaries so
    /// multi-byte Chinese characters and emoji are never split mid-character.
    static func chunkUTF8(_ text: String, maxBytes: Int = CodexRealtimeConstants.maxContextChunkBytes) -> [String] {
        guard !text.isEmpty else { return [] }
        let limit = max(1, maxBytes)
        if text.utf8.count <= limit {
            return [text]
        }

        var chunks: [String] = []
        var current = ""
        var currentBytes = 0

        for char in text {
            let charStr = String(char)
            let charBytes = charStr.utf8.count
            if currentBytes > 0 && currentBytes + charBytes > limit {
                chunks.append(current)
                current = charStr
                currentBytes = charBytes
            } else {
                current.append(char)
                currentBytes += charBytes
            }
        }
        if !current.isEmpty {
            chunks.append(current)
        }
        return chunks
    }
}

// MARK: - Wire Protocol Helpers (URL, Request, Answer SDP, Location Validation, Event Parsing)

enum CodexRealtimeWireProtocol {
    /// Step 1 URL: appends `/realtime/calls` and adds `?intent=quicksilver&architecture=avas`
    /// when `baseURL` points at `/backend-api`.
    static func makeCreateCallURL(baseURL: URL = CodexRealtimeConstants.defaultCodexBaseURL) -> URL {
        var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) ?? URLComponents()
        let trimmedPath = components.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        components.path = trimmedPath.isEmpty ? "/realtime/calls" : "/\(trimmedPath)/realtime/calls"
        if components.path.contains("/backend-api") {
            var items = components.queryItems ?? []
            items.removeAll { $0.name == "intent" || $0.name == "architecture" }
            items.append(URLQueryItem(name: "intent", value: "quicksilver"))
            items.append(URLQueryItem(name: "architecture", value: "avas"))
            components.queryItems = items
        }
        return components.url ?? baseURL.appendingPathComponent("realtime/calls")
    }

    /// Builds the Step 1 HTTP POST JSON request with exact auth headers and Frameless Bidi payload.
    /// Explicitly omits `session.audio` and omits `initial_items` when empty.
    static func makeCreateCallRequest(
        baseURL: URL = CodexRealtimeConstants.defaultCodexBaseURL,
        offerSDP: String,
        voice: CodexRealtimeVoice = .cove,
        instructions: String,
        initialItems: [CodexRealtimeInitialItem] = [],
        credentials: CodexRealtimeCredentials,
        sessionId: String,
        model: String = CodexRealtimeConstants.defaultModel
    ) throws -> URLRequest {
        let url = makeCreateCallURL(baseURL: baseURL)
        var request = URLRequest(url: url, timeoutInterval: CodexRealtimeConstants.createCallTimeoutSeconds)
        request.httpMethod = "POST"
        try applyAuthHeaders(to: &request, credentials: credentials, sessionId: sessionId)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/sdp, text/plain, */*", forHTTPHeaderField: "Accept")

        let _ = voice
        var sessionPayload: [String: Any] = [
            "model": model,
            "instructions": instructions,
            "delegation": [
                "type": "client",
                "ack_filler": true
            ]
        ]
        if !initialItems.isEmpty {
            sessionPayload["initial_items"] = initialItems.map { $0.jsonObject() }
        }
        let bodyObj: [String: Any] = [
            "sdp": offerSDP,
            "session": sessionPayload
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: bodyObj)
        return request
    }

    /// Decodes and normalizes an Answer SDP returned by `POST realtime/calls`.
    /// Supports raw SDP text, JSON objects (`{"sdp": "..."}`, `{"answer": {"sdp": "..."}}`,
    /// `{"data": {"sdp": "..."}}`), and JSON-encoded strings (`"v=0\\r\\n..."`).
    /// Enforces RFC 4566 CRLF line endings with a trailing `\r\n` and a strict `v=0\r\n` prefix.
    static func decodeAnswerSDP(from data: Data) throws -> String {
        guard !data.isEmpty else {
            throw CodexRealtimeError.invalidAnswerSDP
        }
        var raw = String(decoding: data, as: UTF8.self)
        if raw.hasPrefix("\u{FEFF}") {
            raw.removeFirst()
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw CodexRealtimeError.invalidAnswerSDP
        }

        let extracted: String
        if trimmed.hasPrefix("{") {
            guard let jsonObject = (try? JSONSerialization.jsonObject(with: Data(trimmed.utf8))) as? [String: Any] else {
                throw CodexRealtimeError.invalidAnswerSDP
            }
            if let directSDP = jsonObject["sdp"] as? String {
                extracted = directSDP
            } else if let answerObj = jsonObject["answer"] as? [String: Any],
                      let nestedSDP = answerObj["sdp"] as? String {
                extracted = nestedSDP
            } else if let dataObj = jsonObject["data"] as? [String: Any],
                      let nestedSDP = dataObj["sdp"] as? String {
                extracted = nestedSDP
            } else {
                throw CodexRealtimeError.invalidAnswerSDP
            }
        } else if trimmed.hasPrefix("\"") {
            guard let decodedString = try? JSONDecoder().decode(String.self, from: Data(trimmed.utf8)) else {
                throw CodexRealtimeError.invalidAnswerSDP
            }
            extracted = decodedString
        } else {
            extracted = raw
        }

        var candidate = extracted
        if candidate.hasPrefix("\u{FEFF}") {
            candidate.removeFirst()
        }
        let unified = candidate
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        var lines = unified.components(separatedBy: "\n")
        while let first = lines.first, first.trimmingCharacters(in: .whitespaces).isEmpty {
            lines.removeFirst()
        }
        while let last = lines.last, last.trimmingCharacters(in: .whitespaces).isEmpty {
            lines.removeLast()
        }
        guard !lines.isEmpty else {
            throw CodexRealtimeError.invalidAnswerSDP
        }

        let normalized = lines.joined(separator: "\r\n") + "\r\n"
        guard normalized.hasPrefix("v=0\r\n") else {
            throw CodexRealtimeError.invalidAnswerSDP
        }
        return normalized
    }

    /// Extracts and validates `call_id` from the `Location` response header.
    /// Matches the last segment that is either `rtc_*` or a canonical 36-char UUID,
    /// strictly rejecting any `.` / `..` / slash / backslash / percent-encoded path traversal.
    static func extractCallId(fromLocationHeader rawLocation: String?) throws -> String {
        guard let rawLocation else {
            throw CodexRealtimeError.invalidLocationHeader(nil)
        }
        let trimmed = rawLocation.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw CodexRealtimeError.invalidLocationHeader(rawLocation)
        }

        let pathPortion: String
        if let schemeRange = trimmed.range(of: "://") {
            let afterScheme = trimmed[schemeRange.upperBound...]
            if let slashIdx = afterScheme.firstIndex(of: "/") {
                let pathAndRest = afterScheme[slashIdx...]
                pathPortion = String(pathAndRest.split(whereSeparator: { $0 == "?" || $0 == "#" }).first ?? "")
            } else {
                throw CodexRealtimeError.invalidLocationHeader(rawLocation)
            }
        } else {
            pathPortion = String(trimmed.split(whereSeparator: { $0 == "?" || $0 == "#" }).first ?? "")
        }

        let loweredPath = pathPortion.lowercased()
        if pathPortion.contains("\\")
            || loweredPath.contains("%2e")
            || loweredPath.contains("%2f")
            || loweredPath.contains("%5c") {
            throw CodexRealtimeError.invalidLocationHeader(rawLocation)
        }

        let rawSegments = pathPortion.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard !rawSegments.isEmpty else {
            throw CodexRealtimeError.invalidLocationHeader(rawLocation)
        }

        var decodedSegments: [String] = []
        decodedSegments.reserveCapacity(rawSegments.count)
        for rawSeg in rawSegments {
            if rawSeg == "." || rawSeg == ".." {
                throw CodexRealtimeError.invalidLocationHeader(rawLocation)
            }
            guard let decoded = rawSeg.removingPercentEncoding else {
                throw CodexRealtimeError.invalidLocationHeader(rawLocation)
            }
            if decoded == "." || decoded == ".." || decoded.contains("/") || decoded.contains("\\") {
                throw CodexRealtimeError.invalidLocationHeader(rawLocation)
            }
            decodedSegments.append(decoded)
        }

        guard let matched = decodedSegments.last(where: { isValidCallId($0) }) else {
            throw CodexRealtimeError.invalidLocationHeader(rawLocation)
        }
        return matched
    }

    static func isValidCallId(_ candidate: String) -> Bool {
        guard !candidate.isEmpty, candidate != ".", candidate != ".." else { return false }
        if candidate.hasPrefix("rtc_") {
            let suffix = candidate.dropFirst(4)
            guard !suffix.isEmpty else { return false }
            return suffix.allSatisfy { ch in
                ch.isASCII && (ch.isLetter || ch.isNumber || ch == "_" || ch == "-")
            }
        }
        return candidate.count == 36 && UUID(uuidString: candidate) != nil
    }

    /// Step 2 Sideband WebSocket URL: always `wss://api.openai.com/v1/live/<urlEncodedCallId>`.
    static func makeSidebandURL(callId: String) throws -> URL {
        let trimmed = callId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isValidCallId(trimmed) else {
            throw CodexRealtimeError.invalidURL("无效的 call_id")
        }
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-_")
        guard let encoded = trimmed.addingPercentEncoding(withAllowedCharacters: allowed),
              let url = URL(string: "\(CodexRealtimeConstants.sidebandBaseURL)/\(encoded)") else {
            throw CodexRealtimeError.invalidURL("无法构造 Sideband WebSocket 地址")
        }
        return url
    }

    static func makeSidebandRequest(
        callId: String,
        credentials: CodexRealtimeCredentials,
        sessionId: String
    ) throws -> URLRequest {
        let url = try makeSidebandURL(callId: callId)
        var request = URLRequest(url: url, timeoutInterval: 15)
        try applyAuthHeaders(to: &request, credentials: credentials, sessionId: sessionId)
        return request
    }

    static func applyAuthHeaders(
        to request: inout URLRequest,
        credentials: CodexRealtimeCredentials,
        sessionId: String
    ) throws {
        let trimmedToken = credentials.accessToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedToken.isEmpty else {
            throw CodexRealtimeError.notSignedIn
        }
        let trimmedAccountId = credentials.accountId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedAccountId.isEmpty else {
            throw CodexRealtimeError.missingAccountId
        }
        request.setValue("Bearer \(trimmedToken)", forHTTPHeaderField: "Authorization")
        request.setValue(trimmedAccountId, forHTTPHeaderField: "ChatGPT-Account-Id")
        request.setValue(
            CodexRealtimeConstants.alphaHeaderValue,
            forHTTPHeaderField: CodexRealtimeConstants.alphaHeaderName
        )
        request.setValue(CodexRealtimeConstants.originatorHeaderValue, forHTTPHeaderField: "originator")
        request.setValue(sessionId, forHTTPHeaderField: "x-session-id")
        request.setValue(sessionId, forHTTPHeaderField: "session-id")
    }

    // MARK: - Frameless Bidi Event Parsing (7 Event Types)

    static func parseServerEvent(from text: String) -> CodexRealtimeServerEvent? {
        guard let data = text.data(using: .utf8),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let type = obj["type"] as? String else {
            return nil
        }

        switch type {
        case "session.started":
            let session = obj["session"] as? [String: Any]
            let sid = (session?["id"] as? String) ?? (obj["session_id"] as? String)
            return .sessionStarted(sessionId: sid)

        case "session.updated":
            let session = obj["session"] as? [String: Any]
            let sid = (session?["id"] as? String) ?? (obj["session_id"] as? String)
            return .sessionUpdated(sessionId: sid)

        case "input_transcript.added":
            let item = obj["item"] as? [String: Any]
            let itemId = (item?["id"] as? String) ?? (obj["item_id"] as? String)
            let transcript = (item?["text"] as? String)
                ?? (obj["text"] as? String)
                ?? (obj["delta"] as? String)
                ?? ""
            return .inputTranscriptAdded(itemId: itemId, text: transcript)

        case "output_transcript.added":
            let item = obj["item"] as? [String: Any]
            let itemId = (item?["id"] as? String) ?? (obj["item_id"] as? String)
            let transcript = (item?["text"] as? String)
                ?? (obj["text"] as? String)
                ?? (obj["delta"] as? String)
                ?? ""
            return .outputTranscriptAdded(itemId: itemId, text: transcript)

        case "turn.done":
            let turn = obj["turn"] as? [String: Any]
            let roleRaw = ((turn?["role"] as? String) ?? (obj["role"] as? String) ?? "").lowercased()
            let role: CodexRealtimeServerEvent.TurnRole
            switch roleRaw {
            case "user": role = .user
            case "assistant": role = .assistant
            default: role = .unknown
            }
            let transcript = (turn?["transcript"] as? String)
                ?? (turn?["text"] as? String)
                ?? (obj["transcript"] as? String)
                ?? ""
            let itemId = (turn?["id"] as? String) ?? (obj["item_id"] as? String)
            return .turnDone(role: role, transcript: transcript, itemId: itemId)

        case "delegation.created":
            let item = obj["item"] as? [String: Any] ?? obj
            let itemType = (item["type"] as? String)?.lowercased()
            let target = ((item["target"] as? String) ?? (obj["target"] as? String) ?? "").lowercased()
            guard (itemType == nil || itemType == "delegation"), target == "client" else {
                return .unknown(type: type)
            }
            guard let itemId = ((item["id"] as? String) ?? (obj["item_id"] as? String))?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !itemId.isEmpty else {
                return .unknown(type: type)
            }
            let prompt = extractDelegationPrompt(from: item, fallbackRoot: obj)
            return .delegationCreated(itemId: itemId, target: target, prompt: prompt)

        case "error":
            let errObj = obj["error"] as? [String: Any]
            let code = (errObj?["code"] as? String) ?? (obj["code"] as? String)
            let message = (errObj?["message"] as? String)
                ?? (obj["message"] as? String)
                ?? "实时语音服务出现错误"
            return .error(code: code, message: message)

        default:
            return .unknown(type: type)
        }
    }

    private static func extractDelegationPrompt(from item: [String: Any], fallbackRoot: [String: Any]) -> String {
        if let contentArray = item["content"] as? [[String: Any]] {
            let joined = contentArray.compactMap { part -> String? in
                guard let text = part["text"] as? String else { return nil }
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? nil : trimmed
            }.joined(separator: "\n")
            if !joined.isEmpty {
                return joined
            }
        }
        if let direct = (item["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !direct.isEmpty {
            return direct
        }
        if let fallback = (fallbackRoot["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !fallback.isEmpty {
            return fallback
        }
        return ""
    }

    // MARK: - Outbound Frameless Bidi Event Builders

    static func makeDelegationContextAppendPayloads(
        delegationItemId: String,
        text: String,
        channel: CodexRealtimeContextAppendChannel? = nil,
        maxChunkBytes: Int = CodexRealtimeConstants.maxContextChunkBytes
    ) -> [String] {
        CodexRealtimeTextChunker.chunkUTF8(text, maxBytes: maxChunkBytes).compactMap { chunk in
            var payload: [String: Any] = [
                "type": "delegation.context.append",
                "delegation_item_id": delegationItemId,
                "content": [
                    [
                        "type": "input_text",
                        "text": chunk
                    ]
                ]
            ]
            if let channel {
                payload["channel"] = channel.rawValue
            }
            return encodeJSONString(payload)
        }
    }

    static func makeSessionContextAppendPayloads(
        text: String,
        channel: CodexRealtimeContextAppendChannel? = nil,
        maxChunkBytes: Int = CodexRealtimeConstants.maxContextChunkBytes
    ) -> [String] {
        CodexRealtimeTextChunker.chunkUTF8(text, maxBytes: maxChunkBytes).compactMap { chunk in
            var payload: [String: Any] = [
                "type": "session.context.append",
                "content": [
                    [
                        "type": "input_text",
                        "text": chunk
                    ]
                ]
            ]
            if let channel {
                payload["channel"] = channel.rawValue
            }
            return encodeJSONString(payload)
        }
    }

    static func makeSessionClosePayload() -> String {
        encodeJSONString(["type": "session.close"]) ?? "{\"type\":\"session.close\"}"
    }

    private static func encodeJSONString(_ object: [String: Any]) -> String? {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
              let string = String(data: data, encoding: .utf8) else {
            return nil
        }
        return string
    }
}

// MARK: - Credential Provider Seam (Reuses IOSCodexOAuthClient / IOSCodexAuthStore)

protocol CodexRealtimeCredentialProviding: Sendable {
    func resolveCredentials(forceRefresh: Bool) async throws -> CodexRealtimeCredentials
}

/// Production macOS credential resolver reusing `IOSCodexOAuthClient` & `IOSCodexAuthStore`.
final class DesktopCodexRealtimeCredentialProvider: CodexRealtimeCredentialProviding, @unchecked Sendable {
    private weak var settings: DesktopSettings?
    private let tokenFetcher: @Sendable (_ providerId: String, _ forceRefresh: Bool) async throws -> String
    private let accountIdLookup: @Sendable (_ providerId: String) -> String?

    init(
        settings: DesktopSettings,
        tokenFetcher: (@Sendable (_ providerId: String, _ forceRefresh: Bool) async throws -> String)? = nil,
        accountIdLookup: (@Sendable (_ providerId: String) -> String?)? = nil
    ) {
        self.settings = settings
        self.tokenFetcher = tokenFetcher ?? { providerId, forceRefresh in
            try await IOSCodexOAuthClient(providerId: providerId).getValidAccessToken(forceRefresh: forceRefresh)
        }
        self.accountIdLookup = accountIdLookup ?? { providerId in
            let tokens = IOSCodexAuthStore.load(providerId: providerId)
            if let accountId = tokens?.accountId?.trimmingCharacters(in: .whitespacesAndNewlines), !accountId.isEmpty {
                return accountId
            }
            if let idToken = tokens?.idToken, let extracted = Self.extractAccountIdFromJWT(idToken) {
                return extracted
            }
            if let accessToken = tokens?.accessToken, let extracted = Self.extractAccountIdFromJWT(accessToken) {
                return extracted
            }
            return nil
        }
    }

    func resolveCredentials(forceRefresh: Bool) async throws -> CodexRealtimeCredentials {
        let providerId: String? = await MainActor.run { [self] in
            self.settings?.signedInCodexVoiceAccount()?.providerId
        }
        guard let providerId else {
            throw CodexRealtimeError.notSignedIn
        }
        let accessToken = try await tokenFetcher(providerId, forceRefresh)
        let trimmedToken = accessToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedToken.isEmpty else {
            throw CodexRealtimeError.notSignedIn
        }
        let rawAccountId = accountIdLookup(providerId) ?? Self.extractAccountIdFromJWT(trimmedToken)
        let trimmedAccountId = rawAccountId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmedAccountId.isEmpty else {
            throw CodexRealtimeError.missingAccountId
        }
        return CodexRealtimeCredentials(
            accessToken: trimmedToken,
            accountId: trimmedAccountId,
            providerId: providerId
        )
    }

    static func extractAccountIdFromJWT(_ jwt: String) -> String? {
        let parts = jwt.split(separator: ".")
        guard parts.count >= 2 else { return nil }
        var base64 = String(parts[1])
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = base64.count % 4
        if remainder != 0 {
            base64 += String(repeating: "=", count: 4 - remainder)
        }
        guard let data = Data(base64Encoded: base64),
              let payload = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return nil
        }
        if let auth = payload["https://api.openai.com/auth"] as? [String: Any],
           let accountId = (auth["chatgpt_account_id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !accountId.isEmpty {
            return accountId
        }
        if let accountId = (payload["chatgpt_account_id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !accountId.isEmpty {
            return accountId
        }
        return nil
    }
}

// MARK: - HTTP & WebSocket Seams for Deterministic Testing

protocol CodexRealtimeHTTPTransport: Sendable {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

struct URLSessionCodexRealtimeHTTPTransport: CodexRealtimeHTTPTransport {
    let session: URLSession

    init(session: URLSession = .shared) {
        self.session = session
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw CodexRealtimeError.httpFailure(statusCode: 0, message: "无效的网络响应")
        }
        return (data, http)
    }
}

enum CodexRealtimeWebSocketConnectError: Error, Equatable, Sendable {
    case httpStatus(Int, String)
    case transport(String)
}

protocol CodexRealtimeWebSocketConnection: AnyObject, Sendable {
    func sendText(_ text: String) async throws
    func receiveText() async throws -> String
    func close(code: URLSessionWebSocketTask.CloseCode)
}

protocol CodexRealtimeWebSocketConnector: Sendable {
    func connect(request: URLRequest) async throws -> any CodexRealtimeWebSocketConnection
}

final class URLSessionCodexWebSocketConnection: NSObject, CodexRealtimeWebSocketConnection, @unchecked Sendable {
    private let session: URLSession
    private let task: URLSessionWebSocketTask
    private let lock = NSLock()
    private var closed = false

    init(session: URLSession, task: URLSessionWebSocketTask) {
        self.session = session
        self.task = task
        super.init()
    }

    func sendText(_ text: String) async throws {
        let isClosed = lock.withLock { closed }
        guard !isClosed else { throw CodexRealtimeError.sidebandNotConnected }
        try await task.send(.string(text))
    }

    func receiveText() async throws -> String {
        while true {
            let message = try await task.receive()
            switch message {
            case .string(let text):
                return text
            case .data(let data):
                return String(decoding: data, as: UTF8.self)
            @unknown default:
                continue
            }
        }
    }

    func close(code: URLSessionWebSocketTask.CloseCode = .normalClosure) {
        let shouldClose = lock.withLock { () -> Bool in
            guard !closed else { return false }
            closed = true
            return true
        }
        guard shouldClose else { return }
        task.cancel(with: code, reason: nil)
        session.invalidateAndCancel()
    }
}

private final class DesktopWebSocketHandshakeDelegate: NSObject, URLSessionWebSocketDelegate, URLSessionTaskDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Error>?
    private var settled = false

    func install(continuation: CheckedContinuation<Void, Error>) {
        lock.withLock {
            self.continuation = continuation
        }
    }

    func finish(with result: Result<Void, Error>) {
        let cont: CheckedContinuation<Void, Error>? = lock.withLock {
            guard !settled else { return nil }
            settled = true
            let current = continuation
            continuation = nil
            return current
        }
        cont?.resume(with: result)
    }

    func urlSession(
        _ session: URLSession,
        webSocketTask: URLSessionWebSocketTask,
        didOpenWithProtocol protocol: String?
    ) {
        finish(with: .success(()))
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: Error?
    ) {
        let statusCode = (task.response as? HTTPURLResponse)?.statusCode
        if let statusCode, !(200..<300).contains(statusCode) && statusCode != 101 {
            let detail = error?.localizedDescription ?? HTTPURLResponse.localizedString(forStatusCode: statusCode)
            finish(with: .failure(CodexRealtimeWebSocketConnectError.httpStatus(statusCode, detail)))
            return
        }
        let detail = error?.localizedDescription ?? "WebSocket 握手失败"
        finish(with: .failure(CodexRealtimeWebSocketConnectError.transport(detail)))
    }
}

struct URLSessionCodexWebSocketConnector: CodexRealtimeWebSocketConnector {
    func connect(request: URLRequest) async throws -> any CodexRealtimeWebSocketConnection {
        let delegate = DesktopWebSocketHandshakeDelegate()
        let config = URLSessionConfiguration.ephemeral
        config.waitsForConnectivity = false
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        let task = session.webSocketTask(with: request)

        do {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    delegate.install(continuation: continuation)
                    task.resume()
                }
            } onCancel: {
                task.cancel(with: .goingAway, reason: nil)
                session.invalidateAndCancel()
                delegate.finish(with: .failure(CancellationError()))
            }
            return URLSessionCodexWebSocketConnection(session: session, task: task)
        } catch {
            task.cancel(with: .goingAway, reason: nil)
            session.invalidateAndCancel()
            throw error
        }
    }
}

// MARK: - Signaling & Sideband Client

actor CodexRealtimeSignalingClient {
    private let baseURL: URL
    private let credentialProvider: any CodexRealtimeCredentialProviding
    private let httpTransport: any CodexRealtimeHTTPTransport
    private let webSocketConnector: any CodexRealtimeWebSocketConnector
    private let retryDelaysMs: [Int]
    private let sleepFn: @Sendable (Int) async throws -> Void

    private var activeSocket: (any CodexRealtimeWebSocketConnection)?
    private var receiveTask: Task<Void, Never>?

    init(
        baseURL: URL = CodexRealtimeConstants.defaultCodexBaseURL,
        credentialProvider: any CodexRealtimeCredentialProviding,
        httpTransport: any CodexRealtimeHTTPTransport = URLSessionCodexRealtimeHTTPTransport(),
        webSocketConnector: any CodexRealtimeWebSocketConnector = URLSessionCodexWebSocketConnector(),
        retryDelaysMs: [Int] = CodexRealtimeConstants.sideband404RetryDelaysMs,
        sleepFn: (@Sendable (Int) async throws -> Void)? = nil
    ) {
        self.baseURL = baseURL
        self.credentialProvider = credentialProvider
        self.httpTransport = httpTransport
        self.webSocketConnector = webSocketConnector
        self.retryDelaysMs = retryDelaysMs
        self.sleepFn = sleepFn ?? { ms in
            try await Task.sleep(for: .milliseconds(ms))
        }
    }

    // MARK: Step 1 - Create WebRTC Call

    func createCall(
        offerSDP: String,
        voice: CodexRealtimeVoice = .cove,
        instructions: String,
        initialItems: [CodexRealtimeInitialItem] = [],
        sessionId: String = UUID().uuidString.lowercased()
    ) async throws -> CodexRealtimeCallCreationResult {
        var credentials = try await credentialProvider.resolveCredentials(forceRefresh: false)
        var (data, http) = try await executeCreateCall(
            offerSDP: offerSDP,
            voice: voice,
            instructions: instructions,
            initialItems: initialItems,
            credentials: credentials,
            sessionId: sessionId
        )

        if http.statusCode == 401 {
            credentials = try await credentialProvider.resolveCredentials(forceRefresh: true)
            (data, http) = try await executeCreateCall(
                offerSDP: offerSDP,
                voice: voice,
                instructions: instructions,
                initialItems: initialItems,
                credentials: credentials,
                sessionId: sessionId
            )
        }

        guard (200..<300).contains(http.statusCode) else {
            let safeSnippet = Self.extractSafeErrorMessage(from: data)
            throw CodexRealtimeError.httpFailure(statusCode: http.statusCode, message: safeSnippet)
        }

        let answerSDP = try CodexRealtimeWireProtocol.decodeAnswerSDP(from: data)
        let locationHeader = http.value(forHTTPHeaderField: "Location")
        let callId = try CodexRealtimeWireProtocol.extractCallId(fromLocationHeader: locationHeader)

        return CodexRealtimeCallCreationResult(
            callId: callId,
            answerSDP: answerSDP,
            sessionId: sessionId,
            credentials: credentials
        )
    }

    private func executeCreateCall(
        offerSDP: String,
        voice: CodexRealtimeVoice,
        instructions: String,
        initialItems: [CodexRealtimeInitialItem],
        credentials: CodexRealtimeCredentials,
        sessionId: String
    ) async throws -> (Data, HTTPURLResponse) {
        let request = try CodexRealtimeWireProtocol.makeCreateCallRequest(
            baseURL: baseURL,
            offerSDP: offerSDP,
            voice: voice,
            instructions: instructions,
            initialItems: initialItems,
            credentials: credentials,
            sessionId: sessionId
        )
        return try await httpTransport.send(request)
    }

    // MARK: Step 2 - Attach Sideband WebSocket with 404 Backoff Retry

    func attachSideband(
        callId: String,
        sessionId: String,
        credentials: CodexRealtimeCredentials,
        onEvent: @escaping @MainActor @Sendable (CodexRealtimeServerEvent) -> Void,
        onDisconnect: @escaping @MainActor @Sendable (String) -> Void
    ) async throws {
        disconnectSideband(sendCloseFrame: false)

        let request = try CodexRealtimeWireProtocol.makeSidebandRequest(
            callId: callId,
            credentials: credentials,
            sessionId: sessionId
        )

        var lastError: Error?
        let totalAttempts = retryDelaysMs.count + 1
        for attempt in 0..<totalAttempts {
            try Task.checkCancellation()
            do {
                let socket = try await webSocketConnector.connect(request: request)
                activeSocket = socket
                startReceiveLoop(socket: socket, onEvent: onEvent, onDisconnect: onDisconnect)
                return
            } catch is CancellationError {
                throw CancellationError()
            } catch let connectError as CodexRealtimeWebSocketConnectError {
                lastError = connectError
                if case .httpStatus(404, _) = connectError, attempt < retryDelaysMs.count {
                    try await sleepFn(retryDelaysMs[attempt])
                    continue
                }
                switch connectError {
                case .httpStatus(let code, let detail):
                    throw CodexRealtimeError.sidebandConnectFailed(statusCode: code, message: detail)
                case .transport(let detail):
                    throw CodexRealtimeError.sidebandConnectFailed(statusCode: nil, message: detail)
                }
            } catch {
                lastError = error
                throw CodexRealtimeError.sidebandConnectFailed(statusCode: nil, message: error.localizedDescription)
            }
        }

        if let connectError = lastError as? CodexRealtimeWebSocketConnectError,
           case .httpStatus(let code, let detail) = connectError {
            throw CodexRealtimeError.sidebandConnectFailed(statusCode: code, message: detail)
        }
        throw CodexRealtimeError.sidebandConnectFailed(
            statusCode: nil,
            message: lastError?.localizedDescription ?? "Sideband 重试后仍无法连接"
        )
    }

    // MARK: Step 3 - Outbound Frameless Bidi Messages (500-Byte UTF-8 Chunked)

    func sendDelegationContextAppend(
        delegationItemId: String,
        text: String,
        channel: CodexRealtimeContextAppendChannel? = nil
    ) async throws {
        guard let socket = activeSocket else {
            throw CodexRealtimeError.sidebandNotConnected
        }
        let payloads = CodexRealtimeWireProtocol.makeDelegationContextAppendPayloads(
            delegationItemId: delegationItemId,
            text: text,
            channel: channel
        )
        for payload in payloads {
            try Task.checkCancellation()
            try await socket.sendText(payload)
        }
    }

    func sendSessionContextAppend(
        text: String,
        channel: CodexRealtimeContextAppendChannel? = nil
    ) async throws {
        guard let socket = activeSocket else {
            throw CodexRealtimeError.sidebandNotConnected
        }
        let payloads = CodexRealtimeWireProtocol.makeSessionContextAppendPayloads(
            text: text,
            channel: channel
        )
        for payload in payloads {
            try Task.checkCancellation()
            try await socket.sendText(payload)
        }
    }

    func closeGracefully() async {
        if let socket = activeSocket {
            let closePayload = CodexRealtimeWireProtocol.makeSessionClosePayload()
            try? await socket.sendText(closePayload)
        }
        disconnectSideband(sendCloseFrame: false)
    }

    func disconnectSideband(sendCloseFrame: Bool = true) {
        receiveTask?.cancel()
        receiveTask = nil
        let socket = activeSocket
        activeSocket = nil
        guard let socket else { return }
        if sendCloseFrame {
            let closePayload = CodexRealtimeWireProtocol.makeSessionClosePayload()
            Task {
                try? await socket.sendText(closePayload)
                socket.close(code: .normalClosure)
            }
        } else {
            socket.close(code: .normalClosure)
        }
    }

    // MARK: - Receive Loop

    private func startReceiveLoop(
        socket: any CodexRealtimeWebSocketConnection,
        onEvent: @escaping @MainActor @Sendable (CodexRealtimeServerEvent) -> Void,
        onDisconnect: @escaping @MainActor @Sendable (String) -> Void
    ) {
        receiveTask?.cancel()
        receiveTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    let text = try await socket.receiveText()
                    if let event = CodexRealtimeWireProtocol.parseServerEvent(from: text) {
                        await onEvent(event)
                    }
                } catch is CancellationError {
                    return
                } catch {
                    let isStillCurrent = await self?.isCurrentSocket(socket) ?? false
                    if isStillCurrent {
                        await self?.clearSocketIfCurrent(socket)
                        await onDisconnect("实时语音控制通道已断开：\(error.localizedDescription)")
                    }
                    return
                }
            }
        }
    }

    private func isCurrentSocket(_ socket: any CodexRealtimeWebSocketConnection) -> Bool {
        guard let activeSocket else { return false }
        return ObjectIdentifier(activeSocket) == ObjectIdentifier(socket)
    }

    private func clearSocketIfCurrent(_ socket: any CodexRealtimeWebSocketConnection) {
        guard isCurrentSocket(socket) else { return }
        activeSocket = nil
        receiveTask = nil
        socket.close(code: .goingAway)
    }

    private static func extractSafeErrorMessage(from data: Data) -> String {
        guard !data.isEmpty else { return "" }
        if let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            if let errObj = obj["error"] as? [String: Any],
               let msg = errObj["message"] as? String, !msg.isEmpty {
                return String(msg.prefix(240))
            }
            if let msg = obj["detail"] as? String, !msg.isEmpty {
                return String(msg.prefix(240))
            }
            if let msg = obj["message"] as? String, !msg.isEmpty {
                return String(msg.prefix(240))
            }
        }
        let raw = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return String(raw.prefix(240))
    }
}

// MARK: - Prompt & Context Helpers (macOS)

enum DesktopCodexRealtimePromptBuilder {
    static func buildInstructions(agentName: String, soulMarkdown: String? = nil) -> String {
        let name = agentName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "Amber"
            : agentName.trimmingCharacters(in: .whitespacesAndNewlines)
        var sections: [String] = [
            "你是 \(name)，用户的个人 AI 助手，正在通过 macOS 实时全双工语音通话与用户交流。",
            VoiceCallPromptPolicy.spokenStylePrompt,
            """
            【主脑委派规则】
            - 日常闲聊、快速问答、追问澄清请直接自然口语回答。
            \(VoiceCallPromptPolicy.realtimeHangupInstruction)
            - 当用户需要查询联网信息、查看或记录个人记忆、操作日程/待办/工作区文件、运行本地终端或调用 MCP 工具时，立即发起 client 委派（delegation），由 Amber macOS 主脑执行真实工具。
            - 委派执行期间最多用 1 句简短自然的话安抚对方；在收到主脑回传的核实结果前，绝对不要假装正在看屏幕、不要编造进度或臆测内容。
            - 收到主脑回传的结果后，立即用 1–3 句自然口语提炼重点播报；如果主脑提示权限未开启、需要确认或执行受阻/失败，必须第一时间如实口头告知用户，并提醒按文字记录中的步骤处理。
            """
        ]
        if let soul = soulMarkdown?.trimmingCharacters(in: .whitespacesAndNewlines), !soul.isEmpty {
            sections.append("【人设要点（精简）】\n\(String(soul.prefix(600)))")
        }
        return sections.joined(separator: "\n\n")
    }

    static func buildInitialItems(
        from messages: [DesktopMessage],
        maxMessages: Int = 8,
        maxTotalChars: Int = 2_400
    ) -> [CodexRealtimeInitialItem] {
        var collected: [CodexRealtimeInitialItem] = []
        var usedChars = 0

        for message in messages.reversed() {
            guard collected.count < maxMessages else { break }
            guard !message.isHiddenFromTimeline, !message.isVoiceCallSummary else { continue }
            let role: CodexRealtimeInitialItem.Role
            switch message.role {
            case .user: role = .user
            case .assistant: role = .assistant
            default: continue
            }
            let cleaned = stripAssistantBubbleSplitMarkers(text: message.text)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleaned.isEmpty else { continue }
            let clipped = String(cleaned.prefix(400))
            if usedChars + clipped.count > maxTotalChars && !collected.isEmpty {
                break
            }
            usedChars += clipped.count
            collected.append(CodexRealtimeInitialItem(role: role, text: clipped))
        }

        return collected.reversed()
    }
}
