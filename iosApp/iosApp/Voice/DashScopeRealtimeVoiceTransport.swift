import Foundation
#if os(iOS)
@preconcurrency import Shared
#endif

enum DashScopeRealtimeWire {
    static let defaultBase = "wss://dashscope.aliyuncs.com"

    static func socketURL(base: String, model: String) -> URL? {
        socketURL(base: base, options: .init(model: model))
    }

    static func socketURL(base: String, options: DashScopeVoiceOptions) -> URL? {
        guard var parts = socketComponents(base: base, options: options, inference: false) else { return nil }
        parts.path = options.isLive ? "/api-ws/v1/live" : "/api-ws/v1/realtime"
        parts.fragment = nil
        parts.queryItems = [URLQueryItem(name: "model", value: options.isLive ? DashScopeVoiceOptions.liveService : options.modelID)]
        return parts.url
    }

    static func socketComponents(base: String, options: DashScopeVoiceOptions, inference: Bool) -> URLComponents? {
        let address = base.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var parts = URLComponents(string: address.isEmpty ? defaultBase : address),
              let host = parts.host?.lowercased(), !host.isEmpty, parts.user == nil, parts.password == nil else { return nil }
        switch parts.scheme?.lowercased() {
        case "https", "wss": parts.scheme = "wss"
        case "http", "ws": parts.scheme = "ws"
        default: return nil
        }
        let workspace = options.workspaceID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let sharedHost = ["dashscope.aliyuncs.com", "dashscope-intl.aliyuncs.com", "dashscope-us.aliyuncs.com"].contains(host)
        if sharedHost && !workspace.isEmpty && (inference || options.isLive || options.isOmni38) {
            guard let domain = workspaceHost(options) else { return nil }
            parts.host = domain
            parts.scheme = "wss"
        } else if !inference && options.isLive && sharedHost { return nil }
        return parts
    }

    static func workspaceHost(_ options: DashScopeVoiceOptions) -> String? {
        let id = options.workspaceID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard (1...63).contains(id.utf8.count), id.first != "-", id.last != "-",
              id.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }) else { return nil }
        return id + "." + (options.region ?? .beijing).rawValue + ".maas.aliyuncs.com"
    }

    // Both app_config writers accept a partial update of the same non-secret settings.
    static func applying(_ raw: Any, to current: DashScopeVoiceOptions) -> DashScopeVoiceOptions? {
        guard let fields = raw as? [String: String], !fields.isEmpty,
              Set(fields.keys).isSubset(of: ["model", "voice", "region", "workspaceID", "vad"]),
              fields.values.allSatisfy({ $0 == $0.trimmingCharacters(in: .whitespacesAndNewlines) &&
                  $0.rangeOfCharacter(from: .controlCharacters) == nil }) else { return nil }
        var updated = current
        if let model = fields["model"] {
            guard !model.isEmpty else { return nil }
            updated.model = model
        }
        if let voice = fields["voice"] {
            updated.voice = voice
            guard voice.isEmpty || updated.effectiveVoice == voice else { return nil }
        }
        if let region = fields["region"] {
            guard let value = DashScopeVoiceOptions.Region(rawValue: region) else { return nil }
            updated.region = value
        }
        if let vad = fields["vad"] {
            guard let value = DashScopeVAD(rawValue: vad) else { return nil }
            updated.vad = value
        }
        if let workspace = fields["workspaceID"] {
            updated.workspaceID = workspace
            guard workspace.isEmpty || workspaceHost(updated) != nil else { return nil }
        }
        return updated
    }

    static func event(_ type: String, fields: [String: Any] = [:]) -> [String: Any] {
        var frame = fields
        frame["type"] = type
        frame["event_id"] = UUID().uuidString
        return frame
    }

    static func officialBase(_ address: String) -> Bool {
        guard let parts = URLComponents(string: address), let host = parts.host?.lowercased(),
              ["https", "wss"].contains(parts.scheme?.lowercased() ?? ""),
              parts.user == nil, parts.password == nil, parts.port == nil || parts.port == 443 else { return false }
        return ["dashscope.aliyuncs.com", "dashscope-intl.aliyuncs.com", "dashscope-us.aliyuncs.com"].contains(host)
            || host.hasSuffix(".maas.aliyuncs.com")
    }

    static func session(_ options: DashScopeVoiceOptions, instructions: String, allowChat: Bool) -> [String: Any] {
        let tools = GeminiLiveWireProtocol.realtimeTools(supportsSendToChat: allowChat)
        if options.isLive {
            // The URL identifies the Live service. session.model selects the foreground model.
            let session: [String: Any] = [
                "model": DashScopeVoiceOptions.liveModel, "modalities": ["text", "audio"],
                "instructions": instructions, "voice": options.effectiveVoice,
                "input_audio_format": "pcm", "output_audio_format": "pcm",
                "turn_detection": ["type": "duplex"], "delegation": ["type": "client"],
                "tools": tools.filter { $0["name"] as? String != GeminiLiveWireProtocol.delegationToolName }
            ]
            return event("session.update", fields: ["session": session])
        }
        var config: [String: Any] = [
            "modalities": ["text", "audio"], "instructions": instructions,
            "turn_detection": ["type": options.detection],
            "tools": tools.map { tool -> [String: Any] in
                var function = tool
                function.removeValue(forKey: "type")
                return ["type": "function", "function": function]
            }
        ]
        let voice = options.effectiveVoice
        if options.isOmni38 {
            // Omni 3.8 negotiates formats under audio, unlike Qwen Audio 3.1.
            config["audio"] = [
                "input": ["format": ["type": "pcm", "sample_rate": 16000, "sample_format": "s16le", "channels": 1,
                                      "packing": "interleaved", "channel_layout": "mono"]],
                "output": ["format": ["type": "pcm", "sample_rate": 24000],
                           "voice": voice]
            ] as [String: Any]
            config["input_audio_transcription"] = ["model": "qwen3-asr-flash-realtime"]
        } else {
            config["voice"] = voice
            config["input_audio_format"] = "pcm"
            config["output_audio_format"] = "pcm"
            config["input_audio_transcription"] = [String: String]()
        }
        return ["type": "session.update", "session": config]
    }

    static func rejectsSemanticVAD(_ error: [String: Any]) -> Bool {
        let fields = ["param", "code", "message"].compactMap { error[$0] as? String }.joined(separator: " ").lowercased()
        return fields.contains("semantic_vad") || fields.contains("smart_turn") || fields.contains("turn_detection") || fields.contains("unsupported_vad")
    }
}

/// Reuse the PCM capture, ordered uplink, ring, delegation and reconnect lifecycle.
@MainActor
final class DashScopeRealtimeVoiceTransport: GeminiLiveVoiceTransport {
    override var transportName: String { options.isLive ? "dashscope_live" : "dashscope_realtime" }
    override var supportsTimedPrompt: Bool { true }
    override var usesOverlappingSpeech: Bool { options.isLive }
    override var closeFrame: [String: Any]? { options.isLive ? DashScopeRealtimeWire.event("session.close") : nil }
    private var liveCaptionTasks: [String: Task<Void, Never>] = [:]
    private var liveDelegations = Set<String>()
    private var options: DashScopeVoiceOptions
    private var prompt = ""
    private var allowChat = false
    private enum Handshake { case creating, updating, ready }
    private var handshake = Handshake.creating
    private var updateTask: Task<Void, Never>?
    private var transcripts: [String: String] = [:]

    init(configurationProvider: @escaping () -> IOSGeminiLiveConfiguration?,
         delegationExecutor: any CodexRealtimeDelegationExecuting, options: DashScopeVoiceOptions,
         instructions: String, initialItems: [CodexRealtimeInitialItem] = [],
         webSocketFactory: @escaping () -> any GeminiLiveWebSocketTransporting = { URLSessionGeminiLiveWebSocketClient() },
         audioEngine: any GeminiLiveAudioEngine) {
        self.options = options
        super.init(configurationProvider: configurationProvider, delegationExecutor: delegationExecutor,
                   instructions: instructions, initialItems: initialItems, webSocketFactory: webSocketFactory, audioEngine: audioEngine)
    }

    override func socketURL(_ config: IOSGeminiLiveConfiguration) -> URL? {
        DashScopeRealtimeWire.socketURL(base: config.baseUrl, options: options)
    }

    override func socketHeaders(_ config: IOSGeminiLiveConfiguration) -> [String: String] {
        ["Authorization": "Bearer " + config.apiKey]
    }

    override func openSocket(_ socket: any GeminiLiveWebSocketTransporting, url: URL, headers: [String: String],
                             prompt: String, handle: String?, allowChat: Bool) async throws {
        self.prompt = prompt
        self.allowChat = allowChat
        handshake = .creating
        resetLiveSession()
        try await socket.connect(url: url, headers: headers)
        if options.isLive {
            handshake = .updating
            try await socket.send(jsonObject: DashScopeRealtimeWire.session(options, instructions: prompt, allowChat: allowChat))
        }
    }

    private func update(_ socket: any GeminiLiveWebSocketTransporting) {
        handshake = .updating
        updateTask?.cancel()
        let frame = DashScopeRealtimeWire.session(options, instructions: prompt, allowChat: allowChat)
        updateTask = Task { @MainActor [weak self, weak socket] in
            guard let socket, !Task.isCancelled else { return }
            do { try await socket.send(jsonObject: frame) }
            catch {
                if !Task.isCancelled { self?.handleSocketClosed(socket: socket, reason: "百炼语音配置发送失败", recoverable: true) }
            }
        }
    }

    private func resetLiveSession() {
        for task in liveCaptionTasks.values { task.cancel() }
        liveCaptionTasks.removeAll()
        transcripts.removeAll()
        liveDelegations.removeAll()
    }

    override func stopForReconnect() {
        resetLiveSession()
        updateTask?.cancel()
        super.stopForReconnect()
    }

    override func stop() {
        resetLiveSession()
        updateTask?.cancel()
        super.stop()
    }

    override func audioFrame(_ data: Data) -> [String: Any] {
        ["type": options.isLive ? "session.input_audio.append" : "input_audio_buffer.append", "audio": data.base64EncodedString()]
    }

    override func endAudioFrame() -> [String: Any]? {
        audioFrame(Data(repeating: 0, count: 32_000))
    }

    override func sendText(_ text: String, proactive: Bool, socket: any GeminiLiveWebSocketTransporting) async throws {
        if options.isLive {
            let item: [String: Any] = ["type": "message", "role": "user", "content": [["type": "input_text", "text": text]]]
            try await socket.send(jsonObject: DashScopeRealtimeWire.event("session.item.create", fields: ["item": item]))
            return
        }
        try await deliver(["type": "conversation.item.create",
                           "item": ["type": "message", "role": "user", "content": [["type": "input_text", "text": text]]]],
                          socket: socket)
    }

    override func toolResponse(callId: String, name: String, resultText: String, ok: Bool,
                               model: GeminiLiveModel, scheduling: String?) -> [String: Any] {
        if let frame = finishLiveDelegation(id: callId, text: resultText, ok: ok) { return frame }
        let item = ["type": "function_call_output", "call_id": callId, "output": resultText]
        if options.isLive { return DashScopeRealtimeWire.event("session.item.create", fields: ["item": item]) }
        return ["type": "conversation.item.create", "item": item]
    }

    private func finishLiveDelegation(id: String, text: String, ok: Bool) -> [String: Any]? {
        guard liveDelegations.remove(id) != nil else { return nil }
        var fields: [String: Any] = ["delegation_id": id, "content": text]
        if !ok { fields["error"] = ["message": text] }
        return DashScopeRealtimeWire.event("session.commentary.append", fields: fields)
    }

    override func cancellationFrame(id: String) -> [String: Any]? {
        finishLiveDelegation(id: id, text: "用户已取消任务", ok: false)
    }

    override func progressFrame(id: String, status: String) -> [String: Any]? {
        guard options.isLive, liveDelegations.contains(id) else { return nil }
        return DashScopeRealtimeWire.event("session.thinking.append", fields: [
            "delegation_id": id, "content": status
        ])
    }

    override func deliver(_ payload: [String: Any], socket: any GeminiLiveWebSocketTransporting) async throws {
        try await socket.send(jsonObject: payload)
        if options.isLive { return }
        try Task.checkCancellation()
        try await socket.send(jsonObject: ["type": "response.create"])
    }

    override func decodeEvents(_ data: Data, socket: any GeminiLiveWebSocketTransporting) -> [GeminiLiveServerEvent] {
        guard let frame = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = frame["type"] as? String else { return [] }
        switch type {
        case "session.closed": return [.ended]
        case "session.created" where handshake == .creating:
            update(socket)
            return []
        case "session.updated" where handshake == .updating:
            handshake = .ready
            return [.setupComplete]
        case "error":
            let detail = frame["error"] as? [String: Any] ?? [:]
            if !options.isLive, handshake == .updating, options.vad == .semantic, DashScopeRealtimeWire.rejectsSemanticVAD(detail) {
                options.vad = .server
                update(socket)
                return []
            }
            return [.serverError(detail["message"] as? String ?? "百炼实时语音请求失败")]
        default: break
        }
        guard handshake == .ready else { return [] }
        if options.isLive { return liveEvents(frame, type: type, socket: socket) }
        switch type {
        case "input_audio_buffer.speech_started":
            return [.interrupted]
        case "response.audio.delta", "response.output_audio.delta":
            guard let value = frame["delta"] as? String, let audio = Data(base64Encoded: value), !audio.isEmpty else { return [] }
            return [.audioChunk(audio)]
        case "conversation.item.input_audio_transcription.delta", "conversation.item.input_audio_transcription.text",
             "conversation.item.input_audio_transcription.completed", "conversation.item.input_audio_transcription.done",
             "response.audio_transcript.delta", "response.audio_transcript.done",
             "response.output_audio_transcript.delta", "response.output_audio_transcript.done":
            let user = type.hasPrefix("conversation.")
            let id = (user ? "user:" : "model:") + (frame["item_id"] as? String ?? "")
            let previous = transcripts[id] ?? ""
            let delta: String
            if let increment = frame["delta"] as? String {
                delta = increment
                transcripts[id] = previous + increment
            } else if user, frame["text"] != nil || frame["stash"] != nil {
                // text is a confirmed prefix. stash may be revised before the final transcript.
                let preview = (frame["text"] as? String ?? "") + (frame["stash"] as? String ?? "")
                delta = preview.hasPrefix(previous) ? String(preview.dropFirst(previous.count)) : ""
                transcripts[id] = preview
            } else {
                delta = frame["text"] as? String ?? ""
                transcripts[id] = previous + delta
            }
            let finished = type.hasSuffix(".completed") || type.hasSuffix(".done")
            let final = finished ? (frame["transcript"] as? String ?? transcripts[id]) : nil
            if finished { transcripts[id] = nil }
            return [.caption(id: id, user: user, delta: delta, final: final)]
        case "response.function_call_arguments.done":
            guard let call = GeminiLiveWireProtocol.functionCall(frame) else { return [] }
            return [.toolCall([call])]
        case "response.done":
            if let response = frame["response"] as? [String: Any], response["status"] as? String == "failed" {
                return [.serverError("百炼实时语音回复失败")]
            }
            return [.turnComplete]
        default: return []
        }
    }
    // Live emits timestamped deltas, without Realtime's transcript.done or response.done.
    // Coalesce each speaker independently. This timer never gates audio or tool events.
    private func scheduleCaptionEnd(_ id: String, socket: any GeminiLiveWebSocketTransporting) {
        liveCaptionTasks[id]?.cancel()
        liveCaptionTasks[id] = Task { @MainActor [weak self, weak socket] in
            do { try await Task.sleep(for: .milliseconds(650)) } catch { return }
            guard let self, let socket, self.webSocket === socket else { return }
            self.liveCaptionTasks[id] = nil
            self.consume(self.finishCaption(id), from: socket)
        }
    }

    private func finishCaption(_ id: String) -> [GeminiLiveServerEvent] {
        var events: [GeminiLiveServerEvent] = []
        if let text = transcripts.removeValue(forKey: id), !text.isEmpty {
            events.append(.caption(id: id, user: id == "user", delta: "", final: text))
        }
        if id == "model" { events.append(.turnComplete) }
        return events
    }

    private func liveEvents(_ frame: [String: Any], type: String,
                            socket: any GeminiLiveWebSocketTransporting) -> [GeminiLiveServerEvent] {
        switch type {
        case "session.output_audio.delta":
            guard let value = frame["delta"] as? String, let audio = Data(base64Encoded: value),
                  !audio.isEmpty, audio.count.isMultiple(of: 2) else { return [] }
            scheduleCaptionEnd("model", socket: socket)
            return [.audioChunk(audio)]
        case "session.input_transcript.delta", "session.output_transcript.delta":
            guard let delta = frame["delta"] as? String, !delta.isEmpty else { return [] }
            let user = type == "session.input_transcript.delta"
            let id = user ? "user" : "model"
            transcripts[id, default: ""] += delta
            scheduleCaptionEnd(id, socket: socket)
            return [.caption(id: id, user: user, delta: delta, final: nil)]
        case "session.delegation.created":
            guard let id = frame["delegation_id"] as? String, !id.isEmpty,
                  !seenFunctionCallIDs.contains(id), !liveDelegations.contains(id) else { return [] }
            let context = frame["context"] as? [String: Any]
            let messages = context?["messages"] as? [[String: Any]]
            let args = (frame["arguments"] as? String).flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
            let summary = frame["summary"] as? String ?? args?["summary"] as? String
            let latest = messages?.last(where: { $0["role"] as? String == "user" })?["content"] as? String
            let task = [summary, latest].compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }.first { !$0.isEmpty }
            guard let task else { return [.serverError("百炼未提供委派内容")] }
            liveDelegations.insert(id)
            liveCaptionTasks.removeValue(forKey: "user")?.cancel()
            let call = GeminiLiveFunctionCall(id: id, name: GeminiLiveWireProtocol.delegationToolName, task: task, reason: nil)
            return finishCaption("user") + [.toolCall([call])]
        case "session.event":
            guard let event = frame["event"] as? [String: Any], let innerType = event["type"] as? String else { return [] }
            if innerType == "response.function_call_arguments.done" {
                guard let call = GeminiLiveWireProtocol.functionCall(event) else { return [] }
                return [.toolCall([call])]
            }
            guard let item = event["item"] as? [String: Any], item["type"] as? String == "function_call",
                  innerType == "response.output_item.done" || innerType == "output_item.done" || item["status"] as? String == "completed",
                  let call = GeminiLiveWireProtocol.functionCall(item) else { return [] }
            return [.toolCall([call])]
        default: return []
        }
    }

}

#if os(iOS)
extension IOSSharedSettingsStore {
    func saveDashScopeRealtime(apiKey: String, baseUrl: String) throws {
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let slot = IOSCredentialSideTable.dashScopeRealtimeCredentials
        if key.isEmpty {
            if loadVoiceCredential(key: slot) != nil, !deleteVoiceCredential(key: slot) { throw DashScopeConfigError.save }
        } else {
            guard key != IOSCredentialRedactor.mask,
                  let url = DashScopeRealtimeWire.socketURL(base: baseUrl, model: DashScopeVoiceOptions.defaultModel),
                  var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { throw DashScopeConfigError.address }
            components.query = nil
            components.path = ""
            guard let base = components.string else { throw DashScopeConfigError.address }
            let data = try JSONEncoder().encode(["apiKey": key, "baseUrl": base])
            guard storeVoiceCredential(key: slot, value: String(decoding: data, as: UTF8.self)) else { throw DashScopeConfigError.save }
        }
        notifyVoiceSettingsChanged()
    }

    func resolvedDashScopeRealtime() -> IOSGeminiLiveConfiguration? {
        let slot = IOSCredentialSideTable.dashScopeRealtimeCredentials
        if let raw = loadVoiceCredential(key: slot),
           let saved = try? JSONDecoder().decode([String: String].self, from: Data(raw.utf8)),
           let key = saved["apiKey"], !key.isEmpty, let base = saved["baseUrl"] {
            return .init(providerId: slot, providerName: "百炼实时语音", apiKey: key, baseUrl: base)
        }
        func reuse(_ name: String, _ address: String, _ key: String?) -> IOSGeminiLiveConfiguration? {
            guard DashScopeRealtimeWire.officialBase(address), let key = key?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !key.isEmpty, key != IOSCredentialRedactor.mask else { return nil }
            return .init(providerId: name, providerName: name, apiKey: key, baseUrl: address)
        }
        for case let provider as ProviderSetting.OpenAI in snapshot.providers where provider.enabled && provider.authMode == .apiKey {
            if let config = reuse(provider.name, provider.baseUrl, provider.apiKey) { return config }
        }
        for profile in voiceSettings.profiles where profile.provider == .cosyvoice {
            if let config = reuse("CosyVoice", resolvedTtsBaseUrl(for: profile), resolvedTtsApiKey(for: profile)) { return config }
        }
        return reuse("百炼决策模型", DashScopeRealtimeWire.defaultBase, loadJevApiKey(for: .bailianSystemone))
    }
}

enum DashScopeConfigError: LocalizedError {
    case address, save
    var errorDescription: String? {
        self == .address ? "请检查百炼接口地址和 API Key" : "百炼 API Key 保存失败"
    }
}
#endif
