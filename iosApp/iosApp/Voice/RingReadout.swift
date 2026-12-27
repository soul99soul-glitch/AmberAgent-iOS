import AVFoundation
import UIKit
@preconcurrency import Shared

enum RingSpeechPolicy {
    enum Mode: String {
        case full = "完整播报", privacy = "隐私模式", off = "关闭"

        init(enabled: Bool, privacy: Bool) {
            self = enabled ? (privacy ? .privacy : .full) : .off
        }
    }
    enum Persona: String, CaseIterable { case headphones = "仅耳机带人设", always = "始终带人设", neutral = "始终中性" }
    enum Output: Equatable { case silent, notice, full }
    static let modeKey = "ideaRing.readout"
    static let personaKey = "ideaRing.readoutPersona"
    static let notice = "有新回复，方便时看一下。"
    static let ending = "详细内容已发到聊天里。"
    static let maximumSpeechLength = 6_000

    static func output(_ mode: Mode, headphones: Bool, background: Bool, voiceReply: Bool = false) -> Output {
        guard mode != .off, headphones || background || voiceReply else { return .silent }
        return mode == .privacy && !headphones ? .notice : .full
    }

    static func personal(_ persona: Persona, headphones: Bool) -> Bool {
        persona == .always || (persona == .headphones && headphones)
    }

    static func speech(_ text: String) -> String {
        let clean = SpeechTextNormalizer.normalizeForSpeech(text)
        guard clean.count > maximumSpeechLength else { return clean }
        let prefix = clean.prefix(maximumSpeechLength - ending.count - 1)
        let end = prefix.suffix(200).lastIndex(where: { "。！？.!?；;\n".contains($0) })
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
        var voiceOnly = false
    }
    @TaskLocal static var submission: Turn?
    private var generation = UUID()
    private var pending: Turn?
    private var waitTime: IdeaRingBackgroundTime?
    private weak var gateway: MacGatewayStore?
    private var replyPoll: Task<Void, Never>?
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
        gateway = nil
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

    // Typed sends opt into a fresh voice reply only. Keep ordinary text silent and
    // never start a background wait just because the user typed a message.
    func withVoiceReply(_ submit: () -> Void) {
        newPress()
        let turn = mode == .off ? nil : Turn(id: generation, hint: nil, voiceOnly: true)
        Self.$submission.withValue(turn, operation: submit)
    }

    private func currentOutput(voiceReply: Bool) -> RingSpeechPolicy.Output {
        RingSpeechPolicy.output(mode, headphones: headphones, background: isBackground(), voiceReply: voiceReply)
    }

    static func lastUserIndex(_ messages: [UIMessage]) -> Int? {
        messages.lastIndex { $0.role == .user && IosMailboxMessageBridge.shared.kind(message: $0) == nil }
    }

    // Start before the POST (a Mac relay can itself wait 20s). The UIKit assertion
    // expires independently of audio. Never cancel the submitted job on timeout.
    func beginSubmission() {
        guard Self.submission?.id == generation else { return }
        beginWait()
    }

    func finishSubmission() {
        guard Self.submission?.id == generation else { return }
        endWait() // No matching track consumed the submission.
    }

    func waitIfNeeded() {
        guard pending?.voiceOnly == false, ProcessInfo.processInfo.systemUptime < expires else { return }
        beginWait()
        guard waitTime != nil, replyPoll == nil, let gateway, let client else { return }
        let call = callID
        let scope = receipt?.conversationId
        var cursor = receipt?.observedSeq ?? gateway.cloudDialogueCursor
        replyPoll = Task { [weak self] in
            while !Task.isCancelled, gateway.client === client {
                if let call {
                    if let response = try? await client.fetchDeviceCall(callId: call), !Task.isCancelled {
                        self?.relay(id: response.callId, status: response.status, result: response.result, on: gateway)
                    }
                } else if scope != nil || gateway.cloudDialoguePollTask == nil {
                    // Foreground scoped subscriptions stop at lock. Read only this turn's
                    // replies without advancing the timeline cursor or resending submissions.
                    if let page = try? await client.dialogueEventsWithFeatures(after: cursor, conversationId: scope).page,
                       !Task.isCancelled {
                        for event in page.items { self?.receive(event, on: gateway) }
                        cursor = max(cursor, page.nextCursor)
                    }
                }
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
            }
        }
    }

    private func beginWait() {
        guard isBackground(), waitTime == nil, mode != .off else { return }
        waitTime = IdeaRingBackgroundTime()
        if BackgroundGenerationKeepAlive.isAudioKeepAlivePreferenceEnabled() {
            BackgroundAudioKeepAlive.shared.setRingWaiting(true)
        }
        waitTimeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(90)) } catch { return }
            self?.endWait()
        }
    }

    func playbackStarted() {
        IdeaRingDictation.trace("readout: playback started")
        endWait()
    }

    func endWait() {
        replyPoll?.cancel()
        replyPoll = nil
        waitTimeout?.cancel()
        waitTimeout = nil
        waitTime?.finish()
        waitTime = nil
        BackgroundAudioKeepAlive.shared.setRingWaiting(false)
    }

    private func register() -> Bool {
        guard let turn = Self.submission, generation == turn.id else { return false }
        generation = UUID() // Consume this submission once, even if child tasks inherit its context.
        pending = turn
        if !turn.voiceOnly { IdeaRingDictation.trace("readout: tracking reply") }
        expires = ProcessInfo.processInfo.systemUptime + 600
        return true
    }

    func trackLocal(_ message: UIMessage) {
        guard register() else { return }
        localID = ChatMessageProjector.messageId(for: message)
        waitIfNeeded()
    }

    func hint(for message: UIMessage) -> String? {
        guard pending != nil, localID == ChatMessageProjector.messageId(for: message),
              ProcessInfo.processInfo.systemUptime < expires else { return nil }
        return pending?.hint
    }

    func voiceSent(_ clip: VoiceClip, replyingTo user: UIMessage) {
        guard let localID, ChatMessageProjector.messageId(for: user) == localID else { return }
        announce(clip.transcript, clip: clip)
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
        gateway = store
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
              event.isSuccessfulReplyCompletion || (event.voiceMessage?.supported == true &&
                  (event.kind == .assistantReply || (event.kind == .taskResult && event.outcome == .completed))),
              event.conversationId == nil || receipt.conversationId == nil || event.conversationId == receipt.conversationId else { return }
        if let request = event.causedByRequestId {
            guard request == receipt.requestId else { return }
        } else if let input = event.causedByInputId {
            guard input == receipt.eventId else { return }
        } else {
            guard let work = event.workItemId, receipt.workItemIds.contains(work), event.topicId == receipt.topicId,
                  event.seq > (receipt.observedSeq ?? 0) else { return }
        }
        // A typed turn can receive text before its separate voice reply.
        if pending?.voiceOnly == true, event.kind == .assistantReply, event.voiceMessage?.supported != true { return }
        announce(event.text, remote: event.voiceMessage, eventID: event.id, gateway: store)
    }

    func trackRelay(_ result: Result<CrossDeviceCallResponse, Error>, on store: MacGatewayStore) {
        guard case .success(let response) = result, ["pending", "completed", "ok"].contains(response.status), register() else { return }
        callID = response.callId
        gateway = store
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
              status != "pending", result?.objectValue?["accepted"] != .bool(true) else { return }
        guard ["ok", "completed"].contains(status) else {
            pending = nil
            endWait()
            return
        }
        announce(MacGatewayStore.readableCrossDeviceAnswer(result) ?? RingSpeechPolicy.notice)
    }

    private func announce(_ text: String, clip: VoiceClip? = nil, remote: DialogueVoiceMessage? = nil, eventID: String? = nil, gateway: MacGatewayStore? = nil) {
        guard let turn = pending else { return }
        pending = nil
        replyPoll?.cancel()
        replyPoll = nil
        waitTimeout?.cancel()
        defer { if activeID == nil { endWait() } }
        let focus = AppAudioFocus.shared
        guard ProcessInfo.processInfo.systemUptime < expires else {
            IdeaRingDictation.trace("readout: expired")
            return
        }
        guard !focus.busy, !(mediaStart != focus.lastMediaStart && focus.agentMediaActive) else {
            IdeaRingDictation.trace("readout: focus busy")
            return
        }
        let voiceReply = clip != nil || remote?.supported == true
        guard voiceReply || !turn.voiceOnly else { return }
        let output = currentOutput(voiceReply: voiceReply)
        guard output != .silent else {
            IdeaRingDictation.trace("readout: silent by policy")
            return
        }
        AppAudioFocus.shared.interrupt()
        activeID = turn.id
        let lease = IdeaRingBackgroundTime()
        time = lease
        renewPlaybackTimeout()
        routeObserver = NotificationCenter.default.addObserver(forName: AVAudioSession.routeChangeNotification,
                                                               object: nil, queue: .main) { [weak self] note in
            let removed = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue
            MainActor.assumeIsolated {
                guard let self, self.activeID == turn.id else { return }
                if removed || self.currentOutput(voiceReply: voiceReply) != output {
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
            let actual = self.currentOutput(voiceReply: voiceReply)
            guard output == actual, !AppAudioFocus.shared.busy else { self.stop(); return }
            let content = RingSpeechPolicy.content(output: actual, text: remote?.transcript ?? text, clip: audio)
            self.play(content, id: turn.id)
        }
    }

    // Bound a stalled download or chunk, not the total duration of a reply.
    func renewPlaybackTimeout(allowing seconds: Int = 0) {
        guard let id = activeID else { return }
        timeout?.cancel()
        timeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(90 + seconds)) } catch { return }
            guard self?.activeID == id else { return }
            self?.stop()
        }
    }

    private func play(_ content: RingSpeechPolicy.Content?, id: UUID) {
        let finish: @MainActor () -> Void = { [weak self] in
            guard self?.activeID == id else { return }
            self?.stop()
        }
        switch content {
        case .text(let text):
            IdeaRingDictation.trace("readout: starting TTS")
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
            IdeaRingDictation.trace("readout: starting clip")
            voice.onDidPlayToEnd = finish
            voice.onFailure = finish
            renewPlaybackTimeout(allowing: clip.seconds)
            voice.toggle(url: url, fallbackDuration: Double(clip.seconds))
        case nil: finish()
        }
    }

    func owns(_ player: AnyObject) -> Bool { player === tts || player === voice }

    func stop() {
        guard activeID != nil else { return }
        activeID = nil
        endWait()
        work?.cancel()
        timeout?.cancel()
        work = nil
        timeout = nil
        if let routeObserver { NotificationCenter.default.removeObserver(routeObserver) }
        routeObserver = nil
        tts.stop()
        voice.stop()
        let keepAlive = BackgroundAudioKeepAlive.shared
        if let time, keepAlive.isStartingOrActive && !keepAlive.isActive {
            // A generation started while we were speaking. Return the short
            // assertion after its queued engine start, not before it runs.
            BackgroundAudioKeepAlive.defaultBlockingAudioWorkRunner({}, { time.finish() })
        } else {
            time?.finish()
        }
        time = nil
    }
}
