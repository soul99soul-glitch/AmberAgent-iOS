import AVKit
import MediaPlayer
import SwiftUI
import WebKit
import os
@preconcurrency import Shared

/// Only the current owner may stop/deactivate a session. A stale card can disappear much later.
@MainActor
final class AppAudioFocus {
    static let shared = AppAudioFocus()
    weak var recording: IdeaRingDictation?
    weak var call: VoiceCallSession?
    private weak var owner: AnyObject?
    private var pauseOwner: (() -> Void)?
    private let pages = NSHashTable<WKWebView>.weakObjects()

    private weak var agent: AgentMediaPlayback?
    private(set) var lastMediaStart: UUID?
    var agentMediaActive: Bool {
        guard let agent else { return false }
        return agent.source != nil && !agent.paused && !agent.failed
    }

    func started(_ agent: AgentMediaPlayback) {
        self.agent = agent
        lastMediaStart = UUID()
    }

    // Cards can own the session independently of the agent's queue.
    func pauseCard(stop: Bool) -> Bool {
        guard let owner, owner !== agent, owner !== agent?.player else { return false }
        if let audio = owner as? ChatAudioPlayback {
            if RingReadout.shared.owns(audio) { RingReadout.shared.stop() }
            else if stop { audio.stop() }
            else { audio.pause() }
        } else if let video = owner as? AVPlayer {
            video.pause()
            if stop { video.seek(to: .zero) }
        } else if let page = owner as? WKWebView {
            page.pauseAllMediaPlayback()
            if stop { page.evaluateJavaScript("document.querySelectorAll('video').forEach(v => v.currentTime = 0)") }
        } else if let loading = owner as? ChatVideoPlayback {
            loading.stop()
        } else { return false }
        return true
    }

    // All AVPlayer starts wait for keep-alive teardown and session activation.
    func activate(video: Bool, spoken: Bool = false, voiceReplay: Bool = false, completion: @escaping @MainActor (Bool) -> Void) -> OSAllocatedUnfairLock<Bool> {
        let readout = owner.map { RingReadout.shared.owns($0) } == true
        let background = !video && (readout ? RingReadout.shared.isBackground()
            : voiceReplay && UIApplication.shared.applicationState != .active)
        let handoff = background && readout && BackgroundAudioKeepAlive.shared.isActive
        let valid = OSAllocatedUnfairLock(initialState: true)
        let succeeded = OSAllocatedUnfairLock(initialState: false)
        BackgroundAudioKeepAlive.defaultBlockingAudioWorkRunner({
            guard valid.withLock({ $0 }) else { return }
            do {
                let session = AVAudioSession.sharedInstance()
                // The ring wait engine already renders in this session. Switching to
                // spokenAudio during background handoff can fail with !int.
                let reuse = handoff && session.category == .playback && session.mode == .default
                    && session.categoryOptions.contains(.mixWithOthers)
                if !reuse {
                    let mode: AVAudioSession.Mode = video ? .moviePlayback : (spoken && !background ? .spokenAudio : .default)
                    let options: AVAudioSession.CategoryOptions = background ? [.mixWithOthers] : (spoken ? [.duckOthers] : [])
                    try session.setCategory(.playback, mode: mode, options: options)
                    try session.setActive(true)
                }
                BackgroundAudioKeepAlive.recordMediaSessionActivation()
                succeeded.withLock { $0 = true }
            } catch { return }
        }, {
            guard valid.withLock({ $0 }) else { return }
            let ready = succeeded.withLock { $0 }
            if readout && !ready { IdeaRingDictation.trace("readout: session rejected") }
            completion(ready)
        })
        return valid
    }

    func deactivate(_ player: AnyObject, resuming audioOwner: String? = nil) {
        let held = release(player)
        if let audioOwner, BackgroundAudioKeepAlive.shared.resume(for: audioOwner, returningSession: held) { return }
        guard held else { return }
        BackgroundAudioKeepAlive.defaultBlockingAudioWorkRunner({
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }, {})
    }

    var busy: Bool {
        recording?.phase == .listening || call?.isActive == true || VoiceCallRuntimeRegistry.shared.hasActiveCall
    }

    func claim(_ next: AnyObject, pause: @escaping () -> Void) -> Bool {
        guard !busy else { return false }
        if owner !== next {
            interrupt(keeping: next)
            owner = next
        }
        pauseOwner = pause
        return true
    }

    func release(_ player: AnyObject) -> Bool {
        guard owner === player else { return false }
        pauseOwner = nil
        owner = nil
        return true
    }

    func interrupt(keeping next: AnyObject? = nil) {
        let pause = pauseOwner
        pauseOwner = nil
        pause?()
        owner = nil
        for page in pages.allObjects where page !== next { page.pauseAllMediaPlayback() }
        if let next, RingReadout.shared.owns(next) { return }
        RingReadout.shared.stop()
    }

    func register(_ page: WKWebView) { pages.add(page) }

    func webStarted(_ page: WKWebView) {
        guard !busy else { page.pauseAllMediaPlayback(); return }
        if page === AgentMediaPlayback.shared.web {
            if AgentMediaPlayback.shared.paused || UIApplication.shared.applicationState != .active {
                page.pauseAllMediaPlayback()
            }
            return
        }
        _ = claim(page, pause: { [weak page] in page?.pauseAllMediaPlayback() })
    }

    func watchVideo(_ player: AVPlayer) -> NSKeyValueObservation {
        player.observe(\.timeControlStatus, options: [.new]) { [weak self] player, _ in
            Task { @MainActor [weak player] in
                guard let self, let player, player.timeControlStatus != .paused, self.owner !== player else { return }
                if !self.claim(player, pause: { [weak player] in player?.pause() }) { player.pause() }
            }
        }
    }
}

enum MediaPlaybackTool {
    static let name = "media_playback"
    static let guidance = "用户要听或重播刚发的语音条时，直接调用 media_playback(action=play, media_type=voice)，无需 URL，不要再发一条。用户要求分析或总结视频时用 watch_video。用户想听歌、播客或播放视频时，找到可播放来源后可直接调用 media_playback 播放、暂停、继续或停止。锁屏仅支持原生音频，网页视频需亮屏观看。以状态回执为准，加载中不等于已播放。"
    static var declaration: Tool {
        let tool = IosToolExposureBridgeKt.createDynamicWorkflowToolDeclaration(toolId: name, version: "1",
            description: guidance + " play 可用 http(s) 直链、YouTube 链接或沙盒音频文件，省略 url 时取最近的媒体卡片。",
            inputsJson: #"{"type":"object","properties":{"action":{"type":"string","enum":["play","pause","resume","stop","status"]},"url":{"type":"string"},"title":{"type":"string"},"artist":{"type":"string"},"media_type":{"type":"string","enum":["audio","video","voice","auto"]}},"required":["action"]}"#,
            effectClass: "sideEffect")
        return Tool(name: tool.name, description: tool.description_, parameters: tool.parameters,
                    systemPrompt: tool.systemPrompt, needsApproval: false, allowsAutoApproval: true,
                    mandatoryApproval: false, execute: tool.execute)
    }

    struct Request: Decodable {
        let action: String
        let url: String?
        let title: String?
        let artist: String?
        let media_type: String?
    }

    struct Source: Identifiable, Equatable {
        let id = UUID()
        let url: URL
        let video: Bool
        let voiceReplay: Bool
        let youtube: ChatYouTubeVideo?
        let title: String
        let artist: String?
    }

    static func source(_ raw: String, request: Request) -> Source? {
        let kind = request.media_type ?? "auto"
        guard ["auto", "audio", "video", "voice"].contains(kind) else { return nil }
        let audio = ["mp3", "m4a", "aac", "flac", "wav", "aiff", "caf", "ogg", "opus"]
        let video = ["mp4", "mov", "m4v", "webm"]
        let raw = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty, let url = raw.hasPrefix("/") ? URL(fileURLWithPath: raw) : URL(string: raw),
              url.user == nil, url.password == nil else { return nil }
        let ext = url.pathExtension.lowercased()
        let resolved: URL
        if url.isFileURL {
            let file = url.standardizedFileURL.resolvingSymlinksInPath()
            let home = URL(fileURLWithPath: NSHomeDirectory()).resolvingSymlinksInPath()
            guard url.host?.isEmpty != false, file.path.hasPrefix(home.path + "/"),
                  audio.contains(file.pathExtension.lowercased()), kind != "video",
                  (try? file.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else { return nil }
            resolved = file
        } else {
            guard let external = ChatMediaURL.external(raw), external.host?.isEmpty == false else { return nil }
            resolved = external
        }
        let youtube = ChatYouTubeVideo(raw)
        let isVideo = youtube != nil || video.contains(ext) || kind == "video"
        return Source(url: resolved, video: isVideo, voiceReplay: kind == "voice", youtube: youtube,
                      title: request.title ?? (kind == "voice" ? "语音消息" : (isVideo ? "视频" : "音频")), artist: request.artist)
    }

    static func isUnsupportedPage(_ source: Source) -> Bool {
        guard !source.url.isFileURL, source.youtube == nil else { return false }
        let host = source.url.host?.lowercased() ?? ""
        if ["html", "htm", "php", "aspx"].contains(source.url.pathExtension.lowercased()) { return true }
        return host == "b23.tv" || host == "bilibili.com" || host.hasSuffix(".bilibili.com") ||
            host == "youtube.com" || host.hasSuffix(".youtube.com") || host == "youtu.be"
    }

    static func recent(_ messages: [UIMessage], type: String?) -> String? {
        for message in messages.suffix(30).reversed() {
            if type == "voice", message.role != .assistant { continue }
            for part in message.parts.reversed() {
                for item in ((part as? UIMessagePart.Tool)?.output ?? [part]).reversed() {
                    if let audio = item as? UIMessagePart.Audio, type != "video" {
                        let voice = VoiceClip(audio) != nil
                        if voice && message.role != .assistant { continue }
                        if !voice && type == "voice" { continue }
                        return IOSConversationBlobResolver.resolvedFileURL(from: audio.url)?.absoluteString ?? audio.url
                    }
                    if type == "voice" { continue }
                    if let video = item as? UIMessagePart.Video, type != "audio" { return video.url }
                    if let text = item as? UIMessagePart.Text, message.role == .assistant {
                        let plan = ChatMarkdownMediaParser.parse(text.text, completedUTF8Count: text.text.utf8.count)
                        for segment in plan.segments.reversed() {
                            switch segment.kind {
                            case .video(let video) where type != "audio": return video.url
                            case .audio(let audio) where type != "video": return audio.url
                            default: continue
                            }
                        }
                    }
                }
            }
        }
        return nil
    }
}

@MainActor @Observable
final class AgentMediaPlayback {
    static let shared = AgentMediaPlayback()
    private(set) var source: MediaPlaybackTool.Source?
    private(set) var player: AVPlayer?
    private(set) var paused = false
    private(set) var failed = false
    private var ended = false
    @ObservationIgnored weak var web: WKWebView?
    @ObservationIgnored private var activation: OSAllocatedUnfairLock<Bool>?
    @ObservationIgnored private var audioOwner: String?
    @ObservationIgnored private var statusObserver: NSKeyValueObservation?
    @ObservationIgnored private var playbackObserver: NSKeyValueObservation?
    @ObservationIgnored private var timeObserver: Any?
    @ObservationIgnored private var endObserver: NSObjectProtocol?
    @ObservationIgnored private var commands: [(MPRemoteCommand, Any)] = []
    private let foreground: () -> Bool
    init(foreground: @escaping () -> Bool = { UIApplication.shared.applicationState == .active }) {
        self.foreground = foreground
    }

    func execute(_ input: String, messages: [UIMessage] = []) -> String {
        guard let request = try? JSONDecoder().decode(MediaPlaybackTool.Request.self, from: Data(input.utf8)) else {
            return result(error: "invalid_arguments")
        }
        switch request.action {
        case "status": break
        case "stop", "pause":
            let stopping = request.action == "stop"
            let card = AppAudioFocus.shared.pauseCard(stop: stopping)
            if stopping { stop() } else { pause() }
            if card {
                return stopping ? #"{"status":"stopped","target":"card"}"# : #"{"status":"paused","target":"card"}"#
            }
        case "resume":
            guard let source else { return result(error: "no_media") }
            if let issue = play(source) { return issue }
        case "play":
            if request.media_type == "voice", request.url != nil { return result(error: "invalid_arguments") }
            guard let raw = request.url ?? MediaPlaybackTool.recent(messages, type: request.media_type) else {
                return result(error: "missing_url")
            }
            guard let next = MediaPlaybackTool.source(raw, request: request) else { return result(error: "invalid_url") }
            if let issue = play(next) { return issue }
        default: return result(error: "invalid_action")
        }
        return result()
    }

    private func result(error: String? = nil) -> String {
        let status: String
        if failed { status = "failed" }
        else if source == nil { status = "stopped" }
        else if ended { status = "ended" }
        else if paused { status = "paused" }
        else if source?.youtube != nil { status = web == nil ? "opening" : "web_player" }
        else { status = player?.timeControlStatus == .playing ? "playing" : "loading" }
        var object: [String: Any] = ["status": status]
        if let error {
            object["error"] = error
            object["status"] = "rejected"
        }
        if error == "unsupported_webpage" { object["message"] = "该网页无法直接播放，请提供媒体直链或 YouTube 视频链接。" }
        if error == "foreground_required" { object["message"] = "网页和视频需亮屏观看，锁屏可改用音频直链。" }
        if error == nil, let source {
            object["title"] = source.title
            object["artist"] = source.artist
            object["media_type"] = source.voiceReplay ? "voice" : (source.video ? "video" : "audio")
            if let pos = player?.currentTime().seconds, pos.isFinite { object["position"] = pos }
            if let duration = player?.currentItem?.duration.seconds, duration.isFinite { object["duration"] = duration }
        }
        return String(decoding: (try? JSONSerialization.data(withJSONObject: object)) ?? Data(), as: UTF8.self)
    }

    private func play(_ next: MediaPlaybackTool.Source) -> String? {
        if MediaPlaybackTool.isUnsupportedPage(next) {
            return result(error: foreground() ? "unsupported_webpage" : "foreground_required")
        }
        if next.video && !foreground() { return result(error: "foreground_required") }
        guard !AppAudioFocus.shared.busy else { return result(error: "audio_busy") }
        if source != next || failed { stop() }
        if next.youtube != nil {
            guard AppAudioFocus.shared.claim(self, pause: { [weak self] in self?.pause() }) else {
                return result(error: "audio_busy")
            }
            source = next
            AppAudioFocus.shared.started(self)
            paused = false
            web?.setAllMediaPlaybackSuspended(false)
            web?.evaluateJavaScript("document.querySelector('video')?.play()")
            return nil
        }
        let native = player ?? AVPlayer(url: next.url)
        guard AppAudioFocus.shared.claim(native, pause: { [weak self] in self?.pause() }) else {
            return result(error: "audio_busy")
        }
        if player == nil {
            source = next
            player = native
            observe(native, source: next)
        }
        if ended { native.seek(to: .zero) }
        paused = false
        ended = false
        if !next.video { installControls(); updateNowPlaying() }
        AppAudioFocus.shared.started(self)
        activate(native, source: next)
        return nil
    }

    private func activate(_ native: AVPlayer, source: MediaPlaybackTool.Source) {
        let video = source.video
        if audioOwner == nil {
            let owner = "media-" + UUID().uuidString
            audioOwner = owner
            BackgroundAudioKeepAlive.shared.suspend(for: owner, keepingSession: source.voiceReplay && !foreground())
        }
        activation?.withLock { $0 = false }
        activation = AppAudioFocus.shared.activate(video: video, voiceReplay: source.voiceReplay) { [weak self, weak native] activated in
            guard let self, let native, self.player === native else { return }
            self.activation = nil
            guard activated, !AppAudioFocus.shared.busy, !video || self.foreground() else {
                self.pause()
                self.failed = !activated
                return
            }
            native.play()
            self.updateNowPlaying()
        }
    }

    private func releaseSession() {
        activation?.withLock { $0 = false }
        activation = nil
        if let player { AppAudioFocus.shared.deactivate(player, resuming: audioOwner) }
        audioOwner = nil
    }

    private func observe(_ native: AVPlayer, source: MediaPlaybackTool.Source) {
        let id = source.id
        playbackObserver = native.observe(\.timeControlStatus, options: [.new]) { [weak self] native, _ in
            Task { @MainActor [weak native] in
                guard let self, let native, self.player === native, self.activation == nil else { return }
                if native.timeControlStatus == .paused {
                    if !self.paused { self.pause() }
                } else if self.paused {
                    if (!source.video || self.foreground()), !AppAudioFocus.shared.busy { _ = self.play(source) }
                    else { native.pause() }
                } else {
                    self.updateNowPlaying()
                }
            }
        }
        statusObserver = native.currentItem?.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
            guard item.status == .failed else { return }
            Task { @MainActor [weak self] in
                guard let self, self.source?.id == id else { return }
                self.pause()
                self.failed = true
                self.removeControls()
            }
        }
        endObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime,
                                                              object: native.currentItem, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.source?.id == id else { return }
                self.ended = true
                self.pause()
                self.removeControls()
            }
        }
        if !source.video {
            timeObserver = native.addPeriodicTimeObserver(forInterval: CMTime(seconds: 1, preferredTimescale: 1),
                                                          queue: .main) { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.source?.id == id else { return }
                    self.updateNowPlaying()
                }
            }
        }
    }

    func webFailed() {
        pause()
        failed = true
    }

    func pause() {
        guard source != nil else { return }
        paused = true
        player?.pause()
        releaseSession()
        web?.setAllMediaPlaybackSuspended(true)
        updateNowPlaying()
    }

    func stop() {
        _ = AppAudioFocus.shared.release(self)
        if let player {
            player.pause()
            if let timeObserver { player.removeTimeObserver(timeObserver) }
            player.replaceCurrentItem(with: nil)
        }
        releaseSession()
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        if let web {
            web.pauseAllMediaPlayback()
            web.stopLoading()
            _ = AppAudioFocus.shared.release(web)
        }
        web = nil
        timeObserver = nil
        statusObserver = nil
        playbackObserver = nil
        endObserver = nil
        player = nil
        source = nil
        paused = false
        failed = false
        ended = false
        removeControls()
    }

    private func removeControls() {
        if !commands.isEmpty {
            for (command, token) in commands { command.removeTarget(token) }
            commands.removeAll()
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        }
    }

    private func installControls() {
        guard commands.isEmpty else { return }
        let center = MPRemoteCommandCenter.shared()
        for (command, action) in [(center.playCommand, "resume"), (center.pauseCommand, "pause"),
                                  (center.stopCommand, "stop"), (center.togglePlayPauseCommand, "toggle")] {
            let token = command.addTarget { @Sendable [weak self] _ in
                Task { @MainActor in
                    guard let self, let source = self.source, !source.video else { return }
                    if action == "stop" { self.stop() }
                    else if action == "pause" || (action == "toggle" && !self.paused) { self.pause() }
                    else { _ = self.play(source) }
                }
                return .success
            }
            commands.append((command, token))
        }
    }

    private func updateNowPlaying() {
        guard !commands.isEmpty, let source, !source.video, let player else { return }
        var info: [String: Any] = [MPMediaItemPropertyTitle: source.title,
                                  MPNowPlayingInfoPropertyPlaybackRate: paused ? 0 : player.rate]
        if let artist = source.artist { info[MPMediaItemPropertyArtist] = artist }
        if let duration = player.currentItem?.duration.seconds, duration.isFinite { info[MPMediaItemPropertyPlaybackDuration] = duration }
        if player.currentTime().seconds.isFinite { info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = player.currentTime().seconds }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }
}

struct AgentVideoSurface: View {
    private let playback = AgentMediaPlayback.shared
    @Environment(\.scenePhase) private var scene
    @State private var loadFailed = false

    var body: some View {
        if let source = playback.source, source.video {
            ZStack(alignment: .topTrailing) {
                Color.black.ignoresSafeArea()
                if let youtube = source.youtube,
                   let request = youtube.request(bundleID: Bundle.main.bundleIdentifier) {
                    ChatYouTubePlayer(agent: true, request: autoplay(request), original: youtube.original,
                                      loadFailed: $loadFailed)
                        .aspectRatio(16 / 9, contentMode: .fit)
                        .frame(maxHeight: .infinity)
                } else if let player = playback.player {
                    VideoPlayer(player: player)
                }
                if playback.paused, source.youtube != nil, !playback.failed {
                    Button {
                        _ = playback.execute(#"{"action":"resume"}"#)
                    } label: {
                        Image(systemName: "play.circle.fill").font(.largeTitle).foregroundStyle(.white)
                    }
                    .accessibilityLabel("继续播放视频")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                if loadFailed || playback.failed { Text("视频加载失败").foregroundStyle(.white).frame(maxWidth: .infinity, maxHeight: .infinity) }
                Button { playback.stop() } label: {
                    Image(systemName: "xmark").frame(width: 44, height: 44).background(.ultraThinMaterial, in: Circle())
                }.tint(.white).padding().accessibilityLabel("关闭视频")
            }
            .id(source.id)
            .onChange(of: source.id, initial: true) { loadFailed = false }
            .onChange(of: loadFailed) { _, failed in if failed { playback.webFailed() } }
            .onChange(of: scene) { _, phase in if phase == .background { playback.pause() } }
        }
    }

    private func autoplay(_ request: URLRequest) -> URLRequest {
        var changed = request
        changed.url = request.url?.appending(queryItems: [URLQueryItem(name: "autoplay", value: "1")])
        return changed
    }
}
