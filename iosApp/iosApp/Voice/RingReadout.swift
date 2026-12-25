import AVFoundation
import UIKit
@preconcurrency import Shared

enum RingSpeechPolicy {
    enum Mode: String, CaseIterable { case full = "完整播报", privacy = "隐私模式", off = "关闭" }
    enum Persona: String, CaseIterable { case headphones = "仅耳机带人设", always = "始终带人设", neutral = "始终中性" }
    enum Output: Equatable { case silent, notice, full }
    static let modeKey = "ideaRing.readout"
    static let personaKey = "ideaRing.readoutPersona"
    static let notice = "有新回复，方便时看一下。"
    static let ending = "详细内容已发到聊天里。"

    static func output(_ mode: Mode, headphones: Bool, background: Bool) -> Output {
        guard mode != .off, headphones || background else { return .silent }
        return mode == .privacy && !headphones ? .notice : .full
    }

    static func personal(_ persona: Persona, headphones: Bool) -> Bool {
        persona == .always || (persona == .headphones && headphones)
    }

    static func speech(_ text: String) -> String {
        let clean = SpeechTextNormalizer.normalizeForSpeech(text)
        guard clean.count > 168 else { return clean }
        let prefix = clean.prefix(158)
        let end = prefix.lastIndex(where: { "。！？.!?；;\n".contains($0) })
        let excerpt = end.map { String(prefix[...$0]) } ?? String(prefix) + "。"
        return excerpt + ending
    }

    enum Content: Equatable { case text(String), voice(VoiceClip) }
    static func content(output: Output, text: String, clip: VoiceClip?) -> Content? {
        switch output {
        case .silent: return nil
        case .notice: return .text(notice)
        case .full:
            if let clip { return .voice(clip) }
            let value = speech(text)
            return value.isEmpty ? nil : .text(value)
        }
    }
}

/// One active spoken turn. A new press invalidates an older reply even if the network finishes later.
@MainActor
final class RingReadout {
    static let shared = RingReadout()
    struct Turn: Sendable {
        let id: UUID
        let hint: String?
    }
    @TaskLocal static var submission: Turn?
    private var generation = UUID()
    private var pending: Turn?
    private var waitTime: IdeaRingBackgroundTime?
    private var waitTimeout: Task<Void, Never>?
    var isWaitingInBackground: Bool { waitTime != nil }
    var isBackground: () -> Bool = { UIApplication.shared.applicationState != .active }
    private var mediaStart: UUID?
    private var localID: String?
    private var receipt: MacGatewayCloudDialogueReceipt?
    private var callID: String?
    private weak var client: MacGatewayClient?
    private var expires: TimeInterval = 0
    private var time: IdeaRingBackgroundTime?
    private var work: Task<Void, Never>?
    private var timeout: Task<Void, Never>?
    private var routeObserver: NSObjectProtocol?
    private var activeID: UUID?
    var isAnnouncing: Bool { activeID != nil }
    private let tts = IOSTTSPlayer()
    private let voice = ChatAudioPlayback()

    private var mode: RingSpeechPolicy.Mode {
        UserDefaults.standard.string(forKey: RingSpeechPolicy.modeKey).flatMap(RingSpeechPolicy.Mode.init(rawValue:)) ?? .full
    }
    private var headphones: Bool {
        let ports = AVAudioSession.sharedInstance().currentRoute.outputs.map(\.portType)
        return !ports.isEmpty && ports.allSatisfy { [.bluetoothHFP, .bluetoothA2DP, .bluetoothLE, .headphones, .usbAudio].contains($0) }
    }

    func newPress() {
        generation = UUID()
        mediaStart = AppAudioFocus.shared.lastMediaStart
        endWait()
        pending = nil
        receipt = nil
        localID = nil
        callID = nil
        stop()
    }

    func turn(background: Bool) -> Turn? {
        let headset = headphones
        let output = RingSpeechPolicy.output(mode, headphones: headset, background: background)
        guard mode != .off else { return nil }
        guard output == .full else { return Turn(id: generation, hint: nil) }
        let persona = UserDefaults.standard.string(forKey: RingSpeechPolicy.personaKey)
            .flatMap(RingSpeechPolicy.Persona.init(rawValue:)) ?? .headphones
        let tone = RingSpeechPolicy.personal(persona, headphones: headset) ? "沿用当前人设" : "使用中性自然口吻，不使用亲密称呼或昵称"
        let route = headset ? "耳机" : "外放"
        return Turn(id: generation, hint: "戒指语音输入，用户可能没看屏幕。\(route)朗读。\(tone)，简短口语回答，避免长链接、表格和 Markdown 符号。")
    }

    private var currentOutput: RingSpeechPolicy.Output {
        RingSpeechPolicy.output(mode, headphones: headphones, background: isBackground())
    }

    static func lastUserIndex(_ messages: [UIMessage]) -> Int? {
        messages.lastIndex { $0.role == .user && IosMailboxMessageBridge.shared.kind(message: $0) == nil }
    }

    // Keep the POST-to-reply gap alive briefly. Expiration never cancels the remote job.
    func waitIfNeeded() {
        guard pending != nil, receipt != nil || callID != nil, isBackground(), waitTime == nil,
              mode != .off, ProcessInfo.processInfo.systemUptime < expires else { return }
        let lease = IdeaRingBackgroundTime()
        waitTime = lease
        lease.onExpire = { [weak self] in self?.endWait() }
        waitTimeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(25)) } catch { return }
            self?.endWait()
        }
    }

    func endWait() {
        waitTimeout?.cancel()
        waitTimeout = nil
        waitTime?.finish()
        waitTime = nil
    }

    private func register() -> Bool {
        guard let turn = Self.submission, generation == turn.id else { return false }
        generation = UUID() // Consume this submission once, even if child tasks inherit its context.
        pending = turn
        expires = ProcessInfo.processInfo.systemUptime + 600
        return true
    }

    func trackLocal(_ message: UIMessage) {
        guard register() else { return }
        localID = ChatMessageProjector.messageId(for: message)
    }

    func hint(for message: UIMessage) -> String? {
        guard pending != nil, localID == ChatMessageProjector.messageId(for: message),
              ProcessInfo.processInfo.systemUptime < expires else { return nil }
        return pending?.hint
    }

    func completed(_ messages: [UIMessage], baseline: [UIMessage]) {
        guard let localID, pending != nil,
              let input = Self.lastUserIndex(messages),
              ChatMessageProjector.messageId(for: messages[input]) == localID else { return }
        let old = Set(baseline.map(ChatMessageProjector.messageId(for:)))
        let replies = messages[(input + 1)...].filter {
            $0.role == .assistant && !old.contains(ChatMessageProjector.messageId(for: $0))
        }
        let clip = replies.reversed().lazy.flatMap(\.parts).compactMap { ($0 as? UIMessagePart.Audio).flatMap(VoiceClip.init) }.first
        let text = replies.reversed().lazy.map { message in
            message.parts.compactMap { ($0 as? UIMessagePart.Text)?.text }.joined(separator: "\n")
        }.first(where: { !$0.isEmpty }) ?? ""
        announce(text, clip: clip)
    }

    func track(_ result: Result<MacGatewayCloudDialogueReceipt, Error>, on store: MacGatewayStore) {
        guard case .success(let receipt) = result, receipt.state != .cancelled, receipt.outcomeUnknown != true,
              register() else { return }
        self.receipt = receipt
        client = store.client
        waitIfNeeded()
        // Only exact causal IDs can match a reply received before the POST returned.
        for event in store.cloudDialogueEvents.reversed() where event.causedByRequestId == receipt.requestId || event.causedByInputId == receipt.eventId {
            receive(event, on: store)
            if pending == nil { break }
        }
    }

    func receive(_ event: MacGatewayCloudDialogueEvent, on store: MacGatewayStore) {
        guard pending != nil, let receipt, let client, store.client === client,
              event.role == "assistant", !event.isUpfrontAcknowledgement, event.outcomeUnknown != true,
              !event.privateAudienceOnly || event.audienceOwnerId == store.connection?.deviceId,
              event.isSuccessfulReplyCompletion || (event.kind == .assistantReply && event.voiceMessage?.supported == true),
              event.conversationId == nil || receipt.conversationId == nil || event.conversationId == receipt.conversationId else { return }
        if let request = event.causedByRequestId {
            guard request == receipt.requestId else { return }
        } else if let input = event.causedByInputId {
            guard input == receipt.eventId else { return }
        } else {
            guard let work = event.workItemId, receipt.workItemIds.contains(work), event.topicId == receipt.topicId,
                  event.seq > (receipt.observedSeq ?? 0) else { return }
        }
        announce(event.text, remote: event.voiceMessage, eventID: event.id, gateway: store)
    }

    func trackRelay(_ result: Result<CrossDeviceCallResponse, Error>, on store: MacGatewayStore) {
        guard case .success(let response) = result, ["pending", "completed", "ok"].contains(response.status), register() else { return }
        callID = response.callId
        client = store.client
        waitIfNeeded()
        if let done = store.recentCallReceipts.first(where: { $0.callId == response.callId && $0.status != "pending" }) {
            relay(id: done.callId, status: done.status, result: done.result, on: store)
        } else {
            relay(id: response.callId, status: response.status, result: response.result, on: store)
        }
    }

    func relay(id: String, status: String, result: CrossDeviceJSONValue?, on store: MacGatewayStore) {
        guard pending != nil, callID == id, let client, store.client === client,
              ["ok", "completed"].contains(status), result?.objectValue?["accepted"] != .bool(true) else { return }
        let text = ["output", "summary", "text", "message"].compactMap { result?.objectValue?[$0]?.stringValue }.first
        announce(text ?? result?.stringValue ?? RingSpeechPolicy.notice)
    }

    private func announce(_ text: String, clip: VoiceClip? = nil, remote: DialogueVoiceMessage? = nil, eventID: String? = nil, gateway: MacGatewayStore? = nil) {
        guard let turn = pending else { return }
        pending = nil
        defer { endWait() }
        let focus = AppAudioFocus.shared
        guard ProcessInfo.processInfo.systemUptime < expires, !focus.busy,
              !(mediaStart != focus.lastMediaStart && focus.agentMediaActive) else { return }
        let output = currentOutput
        guard output != .silent else { return }
        AppAudioFocus.shared.interrupt()
        activeID = turn.id
        let lease = IdeaRingBackgroundTime()
        time = lease
        lease.onExpire = { [weak self] in self?.stop() }
        timeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(90)) } catch { return }
            self?.stop()
        }
        routeObserver = NotificationCenter.default.addObserver(forName: AVAudioSession.routeChangeNotification,
                                                               object: nil, queue: .main) { [weak self] note in
            let removed = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue
            MainActor.assumeIsolated {
                guard let self, self.activeID == turn.id else { return }
                if removed || self.currentOutput != output {
                    self.stop()
                }
            }
        }
        work = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            var audio = clip
            if let gateway, gateway.client !== self.client || self.client == nil { self.stop(); return }
            if output == .full, let remote, remote.supported, let gateway {
                audio = try? await VoiceMessageTool.resolve(remote.transcript,
                    store: MacGatewayStore.shared.boundSharedSettings ?? IOSSharedSettingsStore(),
                    eventID: eventID, attachment: remote.audioAttachmentId, gateway: gateway)
            }
            guard !Task.isCancelled, self.activeID == turn.id else { return }
            if let gateway, gateway.client !== self.client || self.client == nil { self.stop(); return }
            let actual = self.currentOutput
            guard output == actual, !AppAudioFocus.shared.busy else { self.stop(); return }
            let content = RingSpeechPolicy.content(output: actual, text: remote?.transcript ?? text, clip: audio)
            self.play(content, id: turn.id)
        }
    }

    private func play(_ content: RingSpeechPolicy.Content?, id: UUID) {
        let finish: @MainActor () -> Void = { [weak self] in
            guard self?.activeID == id else { return }
            self?.stop()
        }
        switch content {
        case .text(let text):
            let store = MacGatewayStore.shared.boundSharedSettings ?? IOSSharedSettingsStore()
            let profile = store.activeTtsProfile()
            tts.speak(text: text, profile: profile, apiKey: store.resolvedTtsApiKey(for: profile),
                      baseUrl: store.resolvedTtsBaseUrl(for: profile), onFinishedAll: finish)
        case .voice(let clip):
            let url = IOSConversationBlobResolver.isBlobURL(clip.url.absoluteString)
                ? IOSConversationBlobResolver.resolvedFileURL(from: clip.url.absoluteString) : clip.url
            guard let url, url.isFileURL, FileManager.default.fileExists(atPath: url.path) else {
                play(.text(RingSpeechPolicy.speech(clip.transcript)), id: id)
                return
            }
            voice.onDidPlayToEnd = finish
            voice.onFailure = finish
            voice.toggle(url: url, fallbackDuration: Double(clip.seconds))
        case nil: finish()
        }
    }

    func owns(_ player: AnyObject) -> Bool { player === tts || player === voice }

    func stop() {
        guard activeID != nil else { return }
        activeID = nil
        work?.cancel()
        timeout?.cancel()
        work = nil
        timeout = nil
        if let routeObserver { NotificationCenter.default.removeObserver(routeObserver) }
        routeObserver = nil
        tts.stop()
        voice.stop()
        time?.finish()
        time = nil
    }
}
