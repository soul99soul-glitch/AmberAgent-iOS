import AVFoundation
import Observation
import OSLog
import UIKit

@MainActor @Observable
final class IdeaRingDictation {
    enum Phase: Equatable {
        case idle, listening, transcribing
    }

    struct SendTarget: Equatable {
        let destination: ChatView.ComposerDestination
        let gatewayID: String?
        let cloudScope: String?
        let reply: MacGatewayMessageOriginRef?

        init(destination: ChatView.ComposerDestination, gatewayID: String? = nil,
             cloudScope: String? = nil, reply: MacGatewayMessageOriginRef? = nil) {
            // A main-cloud receipt can select or retire a task while the user speaks.
            // The composer resolves its current task at send time. Unified follow-ups stay explicit.
            self.destination = cloudScope == nil ? destination : .init(role: destination.role, workItemId: nil)
            self.gatewayID = gatewayID
            self.cloudScope = cloudScope
            self.reply = reply
        }
    }

    enum DraftOnly: String {
        case disabled, composing, attachments, targetChanged, inactive, approval, shortcut, remoteBusy
    }

    struct Draft {
        let conversation: String
        let text: String
        var target: SendTarget?
        var draftOnly: DraftOnly?
    }

    // Only fixed event names go to the device log. Never log the transcript or the draft.
    private static let logger = Logger(subsystem: "app.amber.ios", category: "IdeaRingBLE")
    static func trace(_ event: StaticString) {
        logger.notice("Dictation: \(String(describing: event), privacy: .public)")
    }

    struct Composer {
        let owner: UUID
        let read: () -> Draft?
        let apply: (_ text: String, _ send: Bool) -> Void
    }

    @ObservationIgnored weak var call: VoiceCallSession?
    @ObservationIgnored private var live: (any RealtimeRingAudio)?
    @ObservationIgnored private var generation: UInt64 = 0
    private(set) var connected = false
    private(set) var reconnecting = false
    private(set) var inCall = false
    @ObservationIgnored private var backgroundPress = false
    private(set) var phase: Phase = .idle
    private(set) var error: String?
    enum CallInputPriority: String {
        case ring, headphones
    }

    var callInputPriority: CallInputPriority {
        didSet {
            guard oldValue != callInputPriority else { return }
            defaults.set(callInputPriority.rawValue, forKey: Self.priorityKey)
            if connected || reconnecting, call?.audioRoute.isHeadworn == true { call?.ringInputChanged() }
        }
    }

    var autoSend: Bool {
        didSet { defaults.set(autoSend, forKey: Self.autoSendKey) }
    }

    private static let priorityKey = "ideaRing.callInputPriority"
    private static let autoSendKey = "ideaRing.autoSend"
    private let defaults: UserDefaults
    private let delivery: IdeaRingDelivery?
    private let isBackground: () -> Bool
    private let makeBackgroundTime: () -> IdeaRingBackgroundTime
    @ObservationIgnored private var backgroundTime: IdeaRingBackgroundTime?
    private let makeRecognizer: () -> AppleStreamingASRService
    @ObservationIgnored private var composer: Composer?
    @ObservationIgnored private var ignoreAudioUntil: TimeInterval = 0
    @ObservationIgnored private var take: IdeaRingTake?
    @ObservationIgnored private var converter: IdeaRingResampler?
    @ObservationIgnored private var recognizer: AppleStreamingASRService?
    @ObservationIgnored private var timer: Task<Void, Never>?
    @ObservationIgnored private var origin: Draft?
    @ObservationIgnored var linkReady: () -> Bool = { false }

    convenience init(defaults: UserDefaults = .standard,
                     makeRecognizer: @escaping () -> AppleStreamingASRService = { AppleStreamingASRService() }) {
        self.init(defaults: defaults, delivery: nil, makeRecognizer: makeRecognizer)
    }

    init(defaults: UserDefaults = .standard, delivery: IdeaRingDelivery?,
         isBackground: @escaping () -> Bool = { UIApplication.shared.applicationState != .active },
         makeBackgroundTime: @escaping () -> IdeaRingBackgroundTime = { IdeaRingBackgroundTime() },
         makeRecognizer: @escaping () -> AppleStreamingASRService = { AppleStreamingASRService() }) {
        self.delivery = delivery
        self.isBackground = isBackground
        self.makeBackgroundTime = makeBackgroundTime
        self.defaults = defaults
        self.makeRecognizer = makeRecognizer
        callInputPriority = defaults.string(forKey: Self.priorityKey).flatMap(CallInputPriority.init(rawValue:)) ?? .ring
        autoSend = defaults.object(forKey: Self.autoSendKey) as? Bool ?? true
    }

    func setConnected(_ ready: Bool, interrupted: Bool = false) {
        if !ready {
            if interrupted {
                if let take { seal(take, interrupted: true) }
            } else {
                cancel(reason: "cancel: link closed")
            }
        }
        let recovering = !ready && interrupted && (connected || reconnecting)
        guard ready != connected || recovering != reconnecting else { return }
        reconnecting = recovering
        connected = ready
        call?.ringInputChanged(connectionOnly: true)
    }

    func cancelChat() {
        if !inCall { cancel(reason: "cancel: chat changed") }
    }

    func enteredBackground() {
        guard phase != .idle, backgroundTime == nil else { return }
        backgroundPress = true
        let time = makeBackgroundTime()
        backgroundTime = time
        time.onExpire = { [weak self] in self?.cancel(reason: "cancel: background expired") }
        if !inCall { origin = nil }
    }

    func attach(_ composer: Composer) {
        if self.composer?.owner != composer.owner, origin != nil { cancelChat() }
        self.composer = composer
    }

    func detach(_ owner: UUID, enteringBackground: Bool = false) {
        guard composer?.owner == owner else { return }
        if enteringBackground || isBackground() { enteredBackground() }
        if origin != nil { cancelChat() }
        composer = nil
    }

    func cancel(_ message: String? = nil, reason: StaticString = "cancel: user or call") {
        if phase != .idle || message != nil { Self.trace(reason) }
        // A cancelled press can still emit audio. Do not resurrect it as a missing start.
        if let take {
            ignoreAudioUntil = take.released ? take.deadline : ProcessInfo.processInfo.systemUptime + IdeaRingTake.silenceLimit
        }
        if inCall {
            live?.cancelRingAudio()
            call?.cancelRingInput()
        }
        reset(message)
    }

    private func reset(_ message: String? = nil) {
        backgroundTime?.finish()
        backgroundTime = nil
        generation &+= 1
        if AppAudioFocus.shared.recording === self { AppAudioFocus.shared.recording = nil }
        live = nil
        inCall = false
        timer?.cancel()
        timer = nil
        take = nil
        converter = nil
        recognizer?.teardown()
        recognizer = nil
        origin = nil
        error = message
        phase = .idle
        if message != nil {
            timer = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
                self?.error = nil
            }
        }
    }

    private func begin(now: TimeInterval, implicit: Bool) {
        guard linkReady() else { Self.trace("start rejected: link"); return }
        if let call, call.isActive {
            guard connected, call.beginRingInput() else { Self.trace("start rejected: call"); return }
            inCall = true
            live = call.ringLiveTransport
            live?.beginRingAudio()
        } else if !isBackground(), let composer {
            guard let draft = composer.read() else { Self.trace("start rejected: chat unavailable"); return }
            origin = draft
        } else if delivery == nil {
            Self.trace("start rejected: chat unavailable")
            return
        }
        guard let converter = IdeaRingResampler(pcm16: live != nil) else {
            cancel("音频转换失败", reason: "start rejected: converter")
            return
        }
        if !inCall {
            RingReadout.shared.newPress()
            AppAudioFocus.shared.interrupt()
            AppAudioFocus.shared.recording = self
            backgroundPress = isBackground()
        }
        Self.trace(implicit ? "start: first audio" : "start: key")
        error = nil
        let session = IdeaRingTake(now: now)
        take = session
        self.converter = converter
        phase = .listening
        if isBackground() { enteredBackground() }
        armTimer(for: session)
    }

    private func startRecognition() {
        let asr = makeRecognizer()
        recognizer = asr
        asr.requiresFinalResult = true
        asr.setPushToTalkMode(true)
        asr.onFinalTranscript = { [weak self, weak asr] text in
            guard let self, let asr, self.recognizer === asr, self.phase == .transcribing else { return }
            self.finish(text)
        }
        asr.onError = { [weak self, weak asr] _ in
            guard let self, let asr, self.recognizer === asr else { return }
            self.cancel("语音识别失败", reason: "cancel: recognition failed")
        }
        asr.startListening(languageCode: IOSTTSPlayer.resolvedAppLanguageCode())
    }

    func receive(_ frame: IdeaRingFrame) {
        let now = ProcessInfo.processInfo.systemUptime
        // Ignore the entire press while the headset owns the call, including orphan audio packets.
        if let call, call.isActive, call.usesHeadsetInput {
            switch frame {
            case .start, .audio: ignoreAudioUntil = now + IdeaRingTake.silenceLimit
            case .release, .cancel: ignoreAudioUntil = 0
            default: break
            }
            return
        }
        switch frame {
        case .idle: return
        case .malformed:
            Self.trace("ignored: invalid audio packet")
        case .cancel:
            cancel(reason: "cancel: ring key")
            ignoreAudioUntil = now + IdeaRingTake.silenceLimit
        case .start:
            cancel(reason: "cancel: replaced")
            ignoreAudioUntil = 0
            begin(now: now, implicit: false)
        case .audio, .release:
            if frame == .release {
                ignoreAudioUntil = 0
                guard let take else { return }
                guard take.hasAudio else {
                    cancel(reason: "cancel: empty release")
                    ignoreAudioUntil = 0
                    return
                }
            } else if phase == .idle {
                guard case let .audio(_, bytes) = frame, bytes.count == 220 else { return }
                guard now >= ignoreAudioUntil else {
                    ignoreAudioUntil = now + IdeaRingTake.silenceLimit
                    return
                }
                begin(now: now, implicit: true)
            }
            guard let take, let converter else { return }
            let wasReleased = take.released
            let hadAudio = take.hasAudio
            guard let samples = take.accept(frame, now: now) else {
                seal(take)
                return
            }
            if !hadAudio && take.hasAudio {
                Self.trace("first audio")
                if live == nil { startRecognition() }
                guard self.take === take else { return }
            }
            if !samples.isEmpty && !converter.feed(samples, append: appendAudio) {
                cancel("音频转换失败", reason: "cancel: conversion")
                return
            }
            if !wasReleased && take.released {
                Self.trace("release")
                armTimer(for: take)
            }
        }
    }

    private func appendAudio(_ buffer: AVAudioPCMBuffer) {
        if let live {
            guard let pcm = buffer.int16ChannelData?[0],
                  live.appendRingAudio(Data(bytes: pcm, count: Int(buffer.frameLength) * MemoryLayout<Int16>.size))
            else { cancel(reason: "cancel: live transport"); return }
        } else {
            recognizer?.appendAudioBuffer(buffer)
        }
    }

    private func armTimer(for session: IdeaRingTake) {
        timer?.cancel()
        timer = Task { [weak self, weak session] in
            while let session, self?.take === session {
                let now = ProcessInfo.processInfo.systemUptime
                let delay = session.deadline - now
                if delay > 0 {
                    do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                    continue
                }
                guard let self, !Task.isCancelled else { return }
                self.seal(session)
                return
            }
        }
    }

    private func seal(_ session: IdeaRingTake, interrupted: Bool = false) {
        let now = ProcessInfo.processInfo.systemUptime
        guard take === session else { return }
        guard let tail = session.seal(now: now, interrupted: interrupted) else {
            cancel("未收到语音", reason: "cancel: no audio")
            ignoreAudioUntil = 0
            return
        }
        if interrupted { Self.trace("seal: link interrupted") }
        else if !session.released { Self.trace("seal: audio timeout") }
        if !tail.isEmpty { Self.trace("seal: recovered after gap") }
        let drained = converter.map { converter in
            (tail.isEmpty || converter.feed(tail, append: appendAudio)) &&
                take === session && converter.finish(append: appendAudio)
        } ?? false
        // appendAudio may synchronously cancel this take (for example a closed Live transport).
        guard take === session else { return }
        guard drained else {
            cancel("音频转换失败", reason: "cancel: converter drain")
            return
        }
        if let live {
            guard live.finishRingAudio() else { cancel(reason: "cancel: live finish"); return }
            reset()
            call?.ringAudioEnded()
            return
        }
        guard let asr = recognizer else { cancel(reason: "cancel: recognizer missing"); return }
        take = nil
        self.converter = nil
        generation &+= 1
        let token = generation
        phase = .transcribing
        timer?.cancel()
        timer = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(10)) } catch { return }
            guard let self, !Task.isCancelled, self.generation == token else { return }
            self.cancel("语音识别超时", reason: "cancel: recognition timeout")
        }
        asr.commitNow()
    }

    private func finish(_ transcript: String) {
        let text = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        if inCall {
            guard !text.isEmpty, let call else { cancel(reason: "cancel: empty or call ended"); return }
            reset()
            call.commitRingTranscript(text)
            return
        }
        let turn = RingReadout.shared.turn(background: backgroundPress || isBackground())
        if !text.isEmpty, let delivery, origin == nil || isBackground() {
            let time = backgroundTime ?? makeBackgroundTime()
            backgroundTime = nil
            reset()
            RingReadout.$submission.withValue(turn) {
                delivery.submit(text, autoSend: autoSend, time: time)
            }
            return
        }
        guard !text.isEmpty, let composer, let draft = composer.read(),
              let origin, draft.conversation == origin.conversation else {
            cancel(reason: "discarded: empty or session changed")
            return
        }

        let reason: DraftOnly?
        if !autoSend { reason = .disabled }
        else if draft.target != origin.target { reason = .targetChanged }
        else if origin.draftOnly == .attachments { reason = .attachments }
        else { reason = draft.draftOnly }

        let separator = draft.text.isEmpty || draft.text.last?.isWhitespace == true ? "" : "\n"
        let combined = draft.text + separator + text
        reset() // Consume the take before the composer can trigger reentrant callbacks.
        if let reason {
            Self.logger.notice("Dictation: draft only, \(reason.rawValue, privacy: .public)")
            composer.apply(combined, false)
        } else {
            RingReadout.$submission.withValue(turn) {
                composer.apply(combined.trimmingCharacters(in: .whitespacesAndNewlines), true)
            }
        }
    }
}

@MainActor
protocol RealtimeRingAudio: AnyObject {
    var acceptsRingAudio: Bool { get }
    func beginRingAudio()
    func appendRingAudio(_ pcm: Data) -> Bool
    func finishRingAudio() -> Bool
    func cancelRingAudio()
}

extension GeminiLiveVoiceTransport: RealtimeRingAudio {}
