import AVKit
import os
import WebKit
import Observation
import SwiftUI
@preconcurrency import Shared

struct ChatVideoDescriptor: Equatable, Identifiable, Sendable {
    let id: String
    let url: String
    var title: String = "视频"
    var posterURL: String? = nil
    var sourceURL: String? = nil
    var width: Double? = nil
    var height: Double? = nil
    var duration: Double? = nil

    init(id: String, url: String, title: String = "视频", posterURL: String? = nil,
         sourceURL: String? = nil, width: Double? = nil, height: Double? = nil, duration: Double? = nil) {
        self.id = id; self.url = url; self.title = title; self.posterURL = posterURL
        self.sourceURL = sourceURL; self.width = width; self.height = height; self.duration = duration
    }

    init(part: UIMessagePart.Video, id: String) {
        let bridge = IosToolOutputJsonBridge.shared
        func value(_ key: String) -> String? { bridge.metadataString(part: part, key: "app.amber.media.\(key)") }
        let fileName = bridge.metadataString(part: part, key: MessageKt.MEDIA_METADATA_FILE_NAME_KEY)
        let title = OutboundMedia.videoName(value("title") ?? fileName ?? "视频")
        let poster = value("posterURL") ?? part.thumbnailPathValue()
        let durationVal: Double? = value("duration").flatMap(Double.init)
            ?? part.durationSecondsValue()?.doubleValue
        self.init(id: id, url: part.url, title: title, posterURL: poster,
                  sourceURL: value("sourceURL"), width: value("width").flatMap(Double.init),
                  height: value("height").flatMap(Double.init), duration: durationVal)
    }

    var aspectRatio: CGFloat {
        guard let width, let height, width.isFinite, height.isFinite, width > 0, height > 0 else { return 16 / 9 }
        return CGFloat(min(max(width / height, 0.5), 2))
    }

    var playbackURL: URL? {
        if url == ConversationBlobsKt.MISSING_VIDEO_BLOB_PLACEHOLDER_URL { return nil }
        if IOSConversationBlobResolver.isBlobURL(url) {
            return IOSConversationBlobResolver.resolvedFileURL(from: url)
        }
        guard let result = URL(string: url), let scheme = result.scheme?.lowercased() else { return nil }
        if scheme == "file" {
            return FileManager.default.fileExists(atPath: result.path) ? result : nil
        }
        return ["https", "http"].contains(scheme) && result.host != nil ? result : nil
    }

    var durationLabel: String? {
        guard let duration, duration.isFinite, duration >= 0, duration < Double(Int.max) else { return nil }
        let seconds = Int(duration)
        return seconds >= 3600
            ? String(format: "%d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
            : String(format: "%d:%02d", seconds / 60, seconds % 60)
    }
}

struct ChatVideoCard: View {
    let video: ChatVideoDescriptor
    @State private var selected: ChatVideoDescriptor?

    var body: some View {
        if let youtube = ChatYouTubeVideo(video.url) {
            ChatYouTubeCard(video: youtube, title: video.title).id(youtube.original)
        } else {
            fileVideo
        }
    }

    private var fileVideo: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button { selected = video } label: {
                ZStack {
                    AmberTheme.surface2
                    ChatVideoPoster(video: video).allowsHitTesting(false)
                    Image(systemName: "play.circle.fill")
                        .font(.system(size: 52))
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(.white, .black.opacity(0.5))
                }
                .modifier(ChatWidthDrivenAspectRatio(aspectRatio: video.aspectRatio))
                .clipShape(RoundedRectangle(cornerRadius: AmberTheme.radiusXLarge))
            }
            .buttonStyle(.plain)
            .disabled(video.playbackURL == nil)
            .accessibilityLabel("播放\(video.title)")
            Text(video.playbackURL == nil ? "视频文件已不可用" : video.title)
                .font(.caption).foregroundStyle(AmberTheme.muted).lineLimit(2)
            if let source = video.sourceURL, let url = ChatMediaURL.external(source) {
                Link(destination: url) { Label("查看来源", systemImage: "arrow.up.right") }
                    .font(.caption).foregroundStyle(AmberTheme.muted)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .fullScreenCover(item: $selected) { video in ChatVideoPlayerScreen(video: video) }
    }
}

/// Extract a bounded frame without creating a player or taking over the audio session.
actor ChatVideoPosterLoader {
    // Configuration is finished before sharing. AVFoundation supports cancelling
    // an in-flight generation from another thread; no properties change after this.
    private struct FrameRequest: @unchecked Sendable {
        let generator: AVAssetImageGenerator
    }

    static let shared = ChatVideoPosterLoader()
    private let cache = NSCache<NSString, UIImage>()
    private let requests = ChatMediaImageRequests()
    private let diskCache: ChatMediaThumbnailDiskCache

    init(diskCache: ChatMediaThumbnailDiskCache = .shared) {
        self.diskCache = diskCache
        cache.totalCostLimit = 16 * 1024 * 1024
    }

    func clearMemoryCache() {
        cache.removeAllObjects()
    }

    func image(video: ChatVideoDescriptor, pixelLimit: Int = 1000) async throws -> UIImage {
        try Task.checkCancellation()
        let key = "video:\(video.url):poster:\(video.posterURL ?? ""):\(pixelLimit)"
        if let cached = cache.object(forKey: key as NSString) { return cached }
        return try await requests.image(key: key) {
            try await self.load(video: video, pixelLimit: pixelLimit, key: key)
        }
    }

    private func load(video: ChatVideoDescriptor, pixelLimit: Int, key: String) async throws -> UIImage {
        let persist = ChatMediaURL.external(video.url) != nil
            && (video.posterURL == nil || ChatMediaURL.external(video.posterURL ?? "") != nil)
        if persist, let image = await diskCache.image(key: key, pixelLimit: pixelLimit) {
            try Task.checkCancellation()
            cache.setObject(image, forKey: key as NSString, cost: image.cgImage.map { $0.bytesPerRow * $0.height } ?? 0)
            return image
        }
        if let poster = video.posterURL, !poster.isEmpty {
            do {
                let image = try await ChatMediaImageLoader.shared.image(urlString: poster, pixelLimit: pixelLimit)
                try Task.checkCancellation()
                cache.setObject(image, forKey: key as NSString, cost: image.cgImage.map { $0.bytesPerRow * $0.height } ?? 0)
                if persist { await diskCache.store(image, key: key) }
                return image
            } catch {
                // A missing or expired poster must not leave a playable video blank.
                try Task.checkCancellation()
            }
        }
        guard let url = video.playbackURL else { throw URLError(.badURL) }
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: max(1, pixelLimit), height: max(1, pixelLimit))
        let request = FrameRequest(generator: generator)
        let frame = try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<CGImage, Error>) in
                request.generator.generateCGImageAsynchronously(for: .zero) { image, _, error in
                    if let image { continuation.resume(returning: image) }
                    else { continuation.resume(throwing: error ?? URLError(.cannotDecodeContentData)) }
                }
            }
        } onCancel: {
            request.generator.cancelAllCGImageGeneration()
        }
        try Task.checkCancellation()
        let image = UIImage(cgImage: frame)
        cache.setObject(image, forKey: key as NSString, cost: frame.bytesPerRow * frame.height)
        if persist { await diskCache.store(image, key: key) }
        return image
    }
}

private struct ChatVideoPoster: View {
    private struct Resource: Equatable {
        let url: String
        let posterURL: String?
    }
    private struct LoadRequest: Equatable {
        let video: ChatVideoDescriptor
        let viewport: ChatMediaViewport
    }

    let video: ChatVideoDescriptor
    @State private var loaded: (resource: Resource, image: UIImage)?
    @State private var failure: Resource?
    @State private var viewport = ChatMediaViewport.retained

    private var resource: Resource { Resource(url: video.url, posterURL: video.posterURL) }
    private var image: UIImage? { loaded?.resource == resource ? loaded?.image : nil }

    var body: some View {
        ZStack {
            if let image {
                Image(uiImage: image).resizable().aspectRatio(contentMode: .fill)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
        .overlay(alignment: .bottom) {
            HStack(alignment: .bottom, spacing: 8) {
                if failure == resource {
                    Text("无封面").font(.caption).foregroundStyle(AmberTheme.muted).lineLimit(1)
                } else if image == nil && viewport == .loading {
                    ProgressView().controlSize(.small)
                }
                Spacer(minLength: 0)
                if let duration = video.durationLabel {
                    Text(duration).font(.caption.monospacedDigit()).lineLimit(1).fixedSize()
                        .foregroundStyle(.white).padding(5)
                        .background(.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 5))
                }
            }
            .padding(10)
        }
        .accessibilityHidden(true)
        .onGeometryChange(for: ChatMediaViewport?.self) { proxy in
            ChatMediaViewport.position(size: proxy.size,
                                      vertical: proxy.bounds(of: .scrollView(axis: .vertical)),
                                      horizontal: proxy.bounds(of: .scrollView(axis: .horizontal)))
        } action: { if let position = $0 { viewport = position } }
        .task(id: LoadRequest(video: video, viewport: viewport)) {
            if loaded?.resource != resource { loaded = nil }
            if failure != resource { failure = nil }
            guard viewport != .distant else { loaded = nil; return }
            guard viewport == .loading, loaded == nil else { return }
            failure = nil
            do {
                let loaded = try await ChatVideoPosterLoader.shared.image(video: video)
                try Task.checkCancellation()
                self.loaded = (resource, loaded)
            } catch {
                guard !Task.isCancelled else { return }
                failure = resource
            }
        }
    }
}

@MainActor @Observable
final class ChatVideoPlayback {
    private(set) var player: AVPlayer?
    private(set) var failure: String?
    private var statusObservation: NSKeyValueObservation?
    private var focusObservation: NSKeyValueObservation?
    private var failureObservation: NSObjectProtocol?
    private var preparationID: UUID?
    private var audioOwner: String?
    private let audio: AudioDependencies

    @MainActor struct AudioDependencies {
        let suspend: (String) -> Void
        let resume: (String) -> Void
        let activate: () throws -> Void
        let deactivate: () -> Void
        let run: BackgroundAudioKeepAlive.BlockingAudioWorkRunner

        static let live = Self(
            suspend: { BackgroundAudioKeepAlive.shared.suspend(for: $0) },
            resume: { BackgroundAudioKeepAlive.shared.resume(for: $0) },
            activate: ChatVideoPlayback.activateMovieAudio,
            deactivate: ChatVideoPlayback.deactivateMovieAudio,
            run: BackgroundAudioKeepAlive.defaultBlockingAudioWorkRunner
        )
    }

    private nonisolated static func activateMovieAudio() throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playback, mode: .moviePlayback)
        try session.setActive(true)
        BackgroundAudioKeepAlive.recordMediaSessionActivation()
    }

    private nonisolated static func deactivateMovieAudio() {
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    init(audio: AudioDependencies = .live) {
        self.audio = audio
    }

    func prepare(url: URL) async {
        stop()
        failure = nil
        let attempt = UUID()
        preparationID = attempt
        do {
            let asset = AVURLAsset(url: url)
            guard try await asset.load(.isPlayable) else { throw URLError(.cannotDecodeContentData) }
            try Task.checkCancellation()
            guard preparationID == attempt else { return }
            guard AppAudioFocus.shared.claim(self, pause: { [weak self] in self?.stop() }) else {
                failure = "通话或收音中"
                return
            }
            let owner = "video-\(attempt.uuidString)"
            audioOwner = owner
            audio.suspend(owner)
            // Use keep-alive's serial queue so its pending teardown finishes
            // before movie playback takes over the shared audio session.
            let activateAudio = audio.activate
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                audio.run({
                    do {
                        try activateAudio()
                        continuation.resume()
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }, {})
            }
            try Task.checkCancellation()
            guard preparationID == attempt else { return }
            let item = AVPlayerItem(asset: asset)
            let player = AVPlayer(playerItem: item)
            _ = AppAudioFocus.shared.release(self)
            guard AppAudioFocus.shared.claim(player, pause: { [weak player] in player?.pause() }) else { stop(); return }
            self.player = player
            focusObservation = AppAudioFocus.shared.watchVideo(player)
            statusObservation = item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
                guard item.status == .failed else { return }
                let reason = item.error?.localizedDescription ?? "视频暂时无法播放"
                Task { @MainActor [weak self, weak item] in
                    guard let self, let item, self.player?.currentItem === item else { return }
                    self.stop()
                    self.failure = reason
                }
            }
            failureObservation = NotificationCenter.default.addObserver(
                forName: .AVPlayerItemFailedToPlayToEndTime, object: item, queue: .main
            ) { [weak self, weak item] notification in
                let reason = (notification.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error)?.localizedDescription
                    ?? "视频播放中断，请重试"
                Task { @MainActor [weak self, weak item] in
                    guard let self, let item, self.player?.currentItem === item else { return }
                    self.stop()
                    self.failure = reason
                }
            }
            player.play()
        } catch {
            guard preparationID == attempt else { return }
            stop()
            guard !Task.isCancelled else { return }
            failure = error.localizedDescription
        }
    }

    func stop() {
        preparationID = nil
        focusObservation = nil
        let held = AppAudioFocus.shared.release(self)
        let playing = player.map { AppAudioFocus.shared.release($0) } ?? false
        statusObservation = nil
        if let failureObservation { NotificationCenter.default.removeObserver(failureObservation) }
        failureObservation = nil
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        player = nil
        guard let owner = audioOwner else { return }
        audioOwner = nil
        let resumeAudio = audio.resume
        if held || playing { audio.run(audio.deactivate) { resumeAudio(owner) } }
        else { resumeAudio(owner) }
    }
}

struct ChatVideoPlayerScreen: View {
    let video: ChatVideoDescriptor
    @State private var playback = ChatVideoPlayback()
    @State private var retry = 0
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Color.black.ignoresSafeArea()
            if let failure = playback.failure {
                VStack(spacing: 16) {
                    Text("视频无法播放").font(.headline)
                    Text(failure).font(.subheadline).multilineTextAlignment(.center)
                    Button("重试") { retry += 1 }.buttonStyle(.bordered)
                    if let source = video.sourceURL, let url = ChatMediaURL.external(source) {
                        Link("打开来源", destination: url)
                    }
                }
                .foregroundStyle(.white).padding(32).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let player = playback.player {
                ChatSystemVideoPlayer(player: player).ignoresSafeArea()
            } else {
                ProgressView().tint(.white).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            if playback.player == nil {
                Button { dismiss() } label: {
                    Image(systemName: "xmark").font(.body.weight(.semibold)).padding(12)
                        .background(.ultraThinMaterial, in: Circle())
                }
                .tint(.white).padding(16).accessibilityLabel("关闭视频")
            }
        }
        .task(id: retry) {
            guard let url = video.playbackURL else { return }
            await playback.prepare(url: url)
        }
        .onDisappear { playback.stop() }
    }
}

private struct ChatSystemVideoPlayer: UIViewControllerRepresentable {
    let player: AVPlayer

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let controller = AVPlayerViewController()
        controller.player = player
        controller.allowsPictureInPicturePlayback = false
        return controller
    }

    func updateUIViewController(_ controller: AVPlayerViewController, context: Context) {
        if controller.player !== player { controller.player = player }
    }

    static func dismantleUIViewController(_ controller: AVPlayerViewController, coordinator: ()) {
        controller.player = nil
    }
}

// MARK: - Inline Audio Attachment Card (Contract §4.1 & §5.1)

struct ChatAudioDescriptor: Equatable, Identifiable, Sendable {
    let id: String
    let url: String
    let fileName: String
    let mimeType: String
    let fileSizeBytes: Int64?
    let durationSeconds: Double?

    let voice: VoiceClip?
    let title: String?
    let author: String?
    let coverURL: String?

    init(id: String, url: URL, label: String) {
        self.id = id
        self.url = url.absoluteString
        fileName = url.lastPathComponent
        mimeType = ""
        fileSizeBytes = nil
        durationSeconds = nil
        voice = nil
        title = label.isEmpty ? nil : label
        author = nil
        coverURL = nil
    }

    init(part: UIMessagePart.Audio, id: String) {
        voice = VoiceClip(part)
        func value(_ key: String) -> String? {
            IosToolOutputJsonBridge.shared.metadataString(part: part, key: "app.amber.media.\(key)")?.nilIfBlank
        }
        title = value("title")
        author = value("artist") ?? value("author")
        coverURL = value("coverURL") ?? value("posterURL") ?? value("artworkURL")
        self.id = id
        self.url = part.url
        let displayName = part.displayFileName()
        self.fileName = displayName.isEmpty ? "音频" : displayName
        self.mimeType = part.mime
        self.fileSizeBytes = part.fileSizeBytesValue()?.int64Value
        self.durationSeconds = part.durationSecondsValue()?.doubleValue
    }

    var playbackURL: URL? {
        if url == ConversationBlobsKt.MISSING_AUDIO_BLOB_PLACEHOLDER_URL { return nil }
        if IOSConversationBlobResolver.isBlobURL(url) {
            return IOSConversationBlobResolver.resolvedFileURL(from: url)
        }
        guard let result = URL(string: url), let scheme = result.scheme?.lowercased() else { return nil }
        if scheme == "file" {
            return FileManager.default.fileExists(atPath: result.path) ? result : nil
        }
        return ["https", "http"].contains(scheme) && result.host != nil ? result : nil
    }

    var sizeLabel: String? {
        guard let fileSizeBytes, fileSizeBytes > 0 else { return nil }
        return ByteCountFormatter.string(fromByteCount: fileSizeBytes, countStyle: .file)
    }

    static func formatTime(_ seconds: Double?) -> String {
        guard let seconds, seconds.isFinite, seconds >= 0 else { return "0:00" }
        let total = Int(seconds.rounded(.down))
        return total >= 3600
            ? String(format: "%d:%02d:%02d", total / 3600, (total % 3600) / 60, total % 60)
            : String(format: "%d:%02d", total / 60, total % 60)
    }
}

@MainActor @Observable
final class ChatAudioPlayback {
    private(set) var isPlaying = false
    private(set) var currentTime: Double = 0
    private(set) var totalDuration: Double = 0
    private(set) var failure: String?

    @ObservationIgnored var onFirstProgress: (@MainActor (Double) -> Void)?
    @ObservationIgnored var onFailure: (@MainActor () -> Void)?
    @ObservationIgnored var onDidPlayToEnd: (@MainActor () -> Void)?
    private var player: AVPlayer?
    private var timeObserver: Any?
    private var endObserver: NSObjectProtocol?
    private var statusObservation: NSKeyValueObservation?
    @ObservationIgnored private var activation: OSAllocatedUnfairLock<Bool>?
    private var loadedURL: URL?
    private var audioOwner: String?

    func toggle(url: URL, fallbackDuration: Double?) {
        if isPlaying {
            pause()
            return
        }
        failure = nil
        if loadedURL != url || player == nil {
            let start = loadedURL == nil ? currentTime : 0
            stop()
            totalDuration = 0
            loadedURL = url
            if let fallbackDuration, fallbackDuration.isFinite, fallbackDuration > 0 {
                totalDuration = fallbackDuration
            }
            let owner = "audio-\(UUID().uuidString)"
            audioOwner = owner
            let item = AVPlayerItem(url: url)
            let newPlayer = AVPlayer(playerItem: item)
            player = newPlayer
            statusObservation = item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
                guard item.status == .failed else { return }
                Task { @MainActor [weak self] in
                    guard let self, self.audioOwner == owner else { return }
                    self.stop()
                    self.failure = "播放失败，点按重试"
                    self.onFailure?()
                }
            }
            if start > 0 { seek(to: start) }

            let interval = CMTime(seconds: 0.2, preferredTimescale: 600)
            timeObserver = newPlayer.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
                Task { @MainActor [weak self] in
                    guard let self, self.audioOwner == owner else { return }
                    let secs = CMTimeGetSeconds(time)
                    if secs.isFinite && secs >= 0 {
                        self.currentTime = secs
                        if secs > 0, let notify = self.onFirstProgress {
                            self.onFirstProgress = nil
                            notify(secs)
                        }
                    }
                    if let itemDuration = self.player?.currentItem?.duration {
                        let total = CMTimeGetSeconds(itemDuration)
                        if total.isFinite && total > 0 { self.totalDuration = total }
                    }
                }
            }
            endObserver = NotificationCenter.default.addObserver(
                forName: .AVPlayerItemDidPlayToEndTime,
                object: item,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, self.audioOwner == owner else { return }
                    self.pause()
                    self.currentTime = 0
                    self.player?.seek(to: .zero)
                    self.onDidPlayToEnd?()
                }
            }
        }
        guard let player, let audioOwner, AppAudioFocus.shared.claim(self, pause: { [weak self] in self?.pause() }) else {
            failure = "通话或收音中"
            onFailure?()
            return
        }
        let readout = RingReadout.shared.owns(self)
        BackgroundAudioKeepAlive.shared.suspend(for: audioOwner, keepingSession: readout && RingReadout.shared.isBackground())
        if readout { onFirstProgress = { _ in RingReadout.shared.playbackStarted() } }
        isPlaying = true
        activation = AppAudioFocus.shared.activate(video: false) { [weak self, weak player] activated in
            guard let self, let player, self.player === player else { return }
            self.activation = nil
            guard activated, !AppAudioFocus.shared.busy else {
                self.pause()
                self.failure = "音频暂时不可用"
                self.onFailure?()
                return
            }
            player.play()
        }
    }

    func seek(to seconds: Double) {
        guard seconds.isFinite, seconds >= 0 else { return }
        currentTime = seconds
        player?.seek(to: CMTime(seconds: seconds, preferredTimescale: 600))
    }

    func pause() {
        activation?.withLock { $0 = false }
        activation = nil
        player?.pause()
        isPlaying = false
        AppAudioFocus.shared.deactivate(self, resuming: audioOwner)
    }

    func stop(keepSession: Bool = false) {
        activation?.withLock { $0 = false }
        activation = nil
        statusObservation = nil
        isPlaying = false
        currentTime = 0
        if let obs = timeObserver, let player {
            player.removeTimeObserver(obs)
        }
        timeObserver = nil
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
        }
        endObserver = nil
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        player = nil
        loadedURL = nil
        if keepSession {
            _ = AppAudioFocus.shared.release(self)
            if let audioOwner { BackgroundAudioKeepAlive.shared.resume(for: audioOwner) }
        } else {
            AppAudioFocus.shared.deactivate(self, resuming: audioOwner)
        }
        audioOwner = nil
    }
}

struct ChatAudioMetadata {
    var title: String?
    var author: String?
    var artwork: UIImage?
    var duration: Double?

    static func load(url: URL, audio: ChatAudioDescriptor) async -> Self {
        let asset = AVURLAsset(url: url)
        var result = Self(title: audio.title, author: audio.author)
        if let items = try? await asset.load(.commonMetadata) {
            for item in items {
                guard !Task.isCancelled else { return result }
                switch item.commonKey {
                case .commonKeyTitle:
                    if let text = try? await item.load(.stringValue), !text.isEmpty { result.title = text }
                case .commonKeyArtist, .commonKeyAuthor:
                    if let text = try? await item.load(.stringValue), !text.isEmpty { result.author = text }
                case .commonKeyArtwork:
                    if let data = try? await item.load(.dataValue) {
                        result.artwork = try? ChatMediaImageLoader.decode(data: data, pixelLimit: 256)
                    }
                default: break
                }
            }
        }
        if let seconds = try? await asset.load(.duration).seconds, seconds.isFinite, seconds > 0 {
            result.duration = seconds
        }
        if !Task.isCancelled, result.artwork == nil, let cover = audio.coverURL,
           ChatMarkdownMediaParser.validImageURL(cover) {
            result.artwork = try? await ChatMediaImageLoader.shared.image(urlString: cover, pixelLimit: 256)
        }
        return result
    }
}

struct ChatAudioAttachmentCard: View {
    let audio: ChatAudioDescriptor

    var body: some View {
        if let clip = audio.voice {
            VoiceMessageBar(clip: clip).id(clip.url)
        } else {
            ChatAudioPlayerCard(audio: audio).id(audio.url)
        }
    }
}

private struct ChatAudioPlayerCard: View {
    let audio: ChatAudioDescriptor
    @State private var playback = ChatAudioPlayback()
    @State private var metadata = ChatAudioMetadata()
    @State private var playableURL: URL?
    @State private var unavailable = false
    @State private var scrubbing: Double?
    @State private var nearViewport = false

    private var duration: Double {
        let value = playback.totalDuration > 0 ? playback.totalDuration : metadata.duration ?? audio.durationSeconds ?? 0
        return value.isFinite && value > 0 ? value : 0
    }

    var body: some View {
        let title = metadata.title ?? audio.title ?? audio.fileName
        HStack(spacing: 12) {
            ZStack {
                if let artwork = metadata.artwork {
                    Image(uiImage: artwork).resizable().scaledToFill()
                } else {
                    AmberTheme.accent.opacity(0.10)
                    Image(systemName: "waveform").font(.title).foregroundStyle(AmberTheme.accent)
                }
            }
            .frame(width: 76, height: 76)
            .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 6) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(unavailable ? "音频文件已不可用" : title)
                            .font(.subheadline.weight(.semibold)).foregroundStyle(AmberTheme.foreground)
                        Text(playback.failure ?? metadata.author ?? audio.author ?? audio.sizeLabel ?? "音频")
                            .font(.caption).foregroundStyle(AmberTheme.muted)
                    }
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    Button {
                        if let playableURL {
                            playback.toggle(url: playableURL, fallbackDuration: duration)
                        }
                    } label: {
                        Image(systemName: playback.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                            .font(.system(size: 34)).frame(width: 44, height: 44)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(AmberTheme.accent)
                    .disabled(playableURL == nil)
                    .accessibilityLabel(playback.isPlaying ? "暂停音频 \(title)" : "播放音频 \(title)")
                }
                Slider(value: Binding(
                    get: { min(scrubbing ?? playback.currentTime, duration) },
                    set: { scrubbing = $0 }
                ), in: 0...(duration > 0 ? duration : 1)) { editing in
                    if !editing, let target = scrubbing {
                        playback.seek(to: target)
                        scrubbing = nil
                    }
                }
                .disabled(playableURL == nil || duration == 0)
                .tint(AmberTheme.accent)
                .accessibilityLabel("播放进度")
                HStack {
                    Text(ChatAudioDescriptor.formatTime(scrubbing ?? playback.currentTime))
                    Spacer()
                    Text(duration > 0 ? ChatAudioDescriptor.formatTime(duration) : "–:––")
                }
                .font(.caption2.monospacedDigit()).foregroundStyle(AmberTheme.muted)
            }
        }
        .padding(12)
        .background(AmberTheme.surface2.opacity(0.9), in: RoundedRectangle(cornerRadius: AmberTheme.radiusXLarge))
        .overlay(RoundedRectangle(cornerRadius: AmberTheme.radiusXLarge).strokeBorder(AmberTheme.borderSoft, lineWidth: 0.5))
        .onGeometryChange(for: Bool.self) { proxy in
            ChatMediaViewport.position(size: proxy.size,
                                       vertical: proxy.bounds(of: .scrollView(axis: .vertical)),
                                       horizontal: proxy.bounds(of: .scrollView(axis: .horizontal))) == .loading
        } action: { nearViewport = $0 }
        .task(id: nearViewport) {
            guard nearViewport, metadata.artwork == nil, metadata.duration == nil else { return }
            guard let url = audio.playbackURL else { unavailable = true; return }
            playableURL = url
            let loaded = await ChatAudioMetadata.load(url: url, audio: audio)
            if !Task.isCancelled { metadata = loaded }
        }
        .onDisappear { playback.stop() }
    }
}

struct CloudVoiceRow<Content: View>: View {
    let eventID: String
    let voice: DialogueVoiceMessage
    let text: String
    let content: (String) -> Content
    @State private var clip: VoiceClip?
    @State private var resolvedEventID: String?
    @Environment(\.markdownLayoutInvalidationID) private var rowID

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !voice.pureOnly(text) { content(text) }
            if resolvedEventID != eventID {
                Text("录一段话给你…").foregroundStyle(AmberTheme.muted)
                    .frame(minHeight: VoiceMessageBar.barHeight)
                    .transition(.identity)
            } else if let clip {
                VoiceMessageBar(clip: clip).id(clip.url)
            } else {
                content(voice.transcript)
            }
        }
        .task(id: eventID) {
            guard resolvedEventID != eventID else { return }
            let result = try? await VoiceMessageTool.resolve(voice.transcript,
                store: MacGatewayStore.shared.boundSharedSettings, eventID: eventID, attachment: voice.audioAttachmentId)
            guard !Task.isCancelled else { return }
            if let rowID { ChatTimelineRowLayoutInvalidation.markRowDirty(rowID) }
            clip = result
            resolvedEventID = eventID
        }
    }
}

extension DialogueVoiceMessage {
    func pureOnly(_ text: String) -> Bool {
        let caption = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return pureVoice == true || caption.isEmpty || caption == transcript.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

struct VoiceBarInteraction {
    private(set) var expanded = false
    var heard = false

    var transcriptLabel: String { expanded ? "收起文字" : "转文字" }
    var transcriptSymbol: String { expanded ? "captions.bubble.fill" : "captions.bubble" }

    mutating func toggleTranscript(rowID: String?) {
        if let rowID, !rowID.isEmpty {
            ChatTimelineRowLayoutInvalidation.markRowDirty(rowID, remeasureOnChildUpdate: true)
        }
        expanded.toggle()
    }

    mutating func observe(_ time: Double) -> Bool {
        guard time > 0, !heard else { return false }
        heard = true
        return true
    }
}

/// Observes global voice-call / TTS preemption ONLY while a voice message bar is actively
/// playing, so idle `VoiceMessageBar` rows in the timeline carry zero global `@Observable`
/// subscriptions to `VoiceCallSession` or `IOSTTSPlayer`.
@MainActor
final class VoicePlaybackPreemptionMonitor {
    static let shared = VoicePlaybackPreemptionMonitor()
    private var isTracking = false

    static func isGlobalAudioBusy() -> Bool {
        VoiceCallSession.appSession.isActive || IOSTTSPlayer.shared.isSpeaking
    }

    func armIfPlaying(_ player: ChatAudioPlayback) {
        guard player.isPlaying else { return }
        if Self.isGlobalAudioBusy() {
            player.stop(keepSession: true)
            return
        }
        guard !isTracking else { return }
        beginObservation()
    }

    private func beginObservation() {
        guard let active = VoiceMessageBar.active, active.isPlaying else {
            isTracking = false
            return
        }
        isTracking = true
        let busyNow = withObservationTracking {
            Self.isGlobalAudioBusy()
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                self?.handleObservedChange()
            }
        }
        if busyNow {
            isTracking = false
            active.stop(keepSession: true)
        }
    }

    private func handleObservedChange() {
        isTracking = false
        guard let active = VoiceMessageBar.active, active.isPlaying else { return }
        if Self.isGlobalAudioBusy() {
            active.stop(keepSession: true)
        } else {
            beginObservation()
        }
    }
}

/// Independent leaf view for the 28-bar voice message waveform.
/// Precomputes bar heights once from `seconds`, batches all 28 bars into at most 2 `Path` fills
/// (played vs. unplayed), and isolates 5Hz `player.currentTime` observation from `VoiceMessageBar`.
struct VoiceWaveformView: View {
    let player: ChatAudioPlayback
    let levels: [CGFloat]
    let maxWidth: CGFloat

    static func barLevels(for seconds: Int) -> [CGFloat] {
        (0..<28).map { i in
            CGFloat(0.2 + 0.8 * abs(sin(Double(i + seconds) * 1.73) * cos(Double(i) * 0.37)))
        }
    }

    static func buildPaths(
        size: CGSize,
        levels: [CGFloat],
        progress: Double
    ) -> (played: Path, unplayed: Path) {
        guard !levels.isEmpty, size.width > 0, size.height > 0 else {
            return (Path(), Path())
        }
        let count = levels.count
        let step = size.width / CGFloat(count)
        let barWidth = step * 0.65
        let cornerSize = CGSize(width: 2, height: 2)
        var played = Path()
        var unplayed = Path()
        for (i, level) in levels.enumerated() {
            let height = size.height * level
            let rect = CGRect(
                x: CGFloat(i) * step,
                y: (size.height - height) / 2,
                width: barWidth,
                height: height
            )
            if Double(i) / Double(count) < progress {
                played.addRoundedRect(in: rect, cornerSize: cornerSize)
            } else {
                unplayed.addRoundedRect(in: rect, cornerSize: cornerSize)
            }
        }
        return (played, unplayed)
    }

    var body: some View {
        let accent = AmberTheme.accent
        let progress = player.currentTime / max(player.totalDuration, 1)
        Canvas { context, size in
            let paths = Self.buildPaths(size: size, levels: levels, progress: progress)
            if !paths.played.isEmpty {
                context.fill(paths.played, with: .color(accent))
            }
            if !paths.unplayed.isEmpty {
                context.fill(paths.unplayed, with: .color(accent.opacity(0.4)))
            }
        }
        .frame(maxWidth: maxWidth)
        .frame(height: 24)
    }
}

struct VoiceMessageBar: View {
    let clip: VoiceClip
    private let waveformLevels: [CGFloat]
    @State private var player = ChatAudioPlayback()
    @Environment(\.markdownLayoutInvalidationID) private var rowID
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.chatLiveEntranceKey) private var entranceKey
    @State private var interaction = VoiceBarInteraction()
    @State private var notice: String?
    @MainActor static weak var active: ChatAudioPlayback?
    static let barHeight: CGFloat = 44
    static func waveWidth(_ seconds: Int) -> CGFloat { 58 + 86 * sqrt(CGFloat(seconds) / 60) }
    private var heardKey: String { "voice.heard." + clip.url.lastPathComponent }

    #if DEBUG
    static var onToggleAvailableForTesting: ((String?, @escaping () -> Void) -> Void)?
    #endif

    init(clip: VoiceClip) {
        self.clip = clip
        self.waveformLevels = VoiceWaveformView.barLevels(for: clip.seconds)
    }

    var body: some View {
        #if DEBUG
        let _ = Self.onToggleAvailableForTesting?(rowID, toggleTranscript)
        #endif
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 4) {
                Button(action: toggle) {
                    HStack(spacing: 8) {
                        Image(systemName: player.isPlaying ? "pause.fill" : "play.fill").frame(width: 18)
                        VoiceWaveformView(
                            player: player,
                            levels: waveformLevels,
                            maxWidth: Self.waveWidth(clip.seconds)
                        )
                        Text("\(clip.seconds)″").font(.subheadline.monospacedDigit()).fixedSize()
                    }
                    .padding(.horizontal, 12).frame(minHeight: Self.barHeight)
                    .background(AmberTheme.surface2, in: Capsule())
                    .overlay(alignment: .topTrailing) {
                        if !interaction.heard { Circle().fill(.red).frame(width: 7, height: 7) }
                    }
                }
                .accessibilityLabel("\(player.isPlaying ? "暂停" : "播放")语音，\(clip.seconds)秒")
                Button(action: toggleTranscript) {
                    Image(systemName: interaction.transcriptSymbol)
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(interaction.expanded ? AmberTheme.accent : AmberTheme.muted)
                        .frame(width: 28, height: 28)
                        .background(AmberTheme.accent.opacity(interaction.expanded ? 0.12 : 0.05),
                                    in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                        .frame(width: Self.barHeight, height: Self.barHeight)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel(Text(verbatim: interaction.transcriptLabel))
            }
            .buttonStyle(.plain).foregroundStyle(AmberTheme.accent)
            .contextMenu {
                Button(action: toggleTranscript) {
                    Label(interaction.transcriptLabel, systemImage: interaction.transcriptSymbol)
                }
            }
            if interaction.expanded {
                ChatAssistantText {
                    Text(verbatim: clip.transcript).textSelection(.enabled)
                }
                .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.96, anchor: .top)))
            }
            if let notice { Text(verbatim: notice).font(.caption).foregroundStyle(AmberTheme.muted) }
        }
        .chatLiveEntrance(key: "\(entranceKey ?? ""):voice:\(clip.url.lastPathComponent)", isLive: entranceKey != nil)
        .onAppear {
            interaction.heard = UserDefaults.standard.bool(forKey: heardKey)
            player.onFirstProgress = { seconds in
                if interaction.observe(seconds) {
                    UserDefaults.standard.set(true, forKey: heardKey)
                }
            }
            player.onDidPlayToEnd = { [player] in
                player.stop(keepSession: VoicePlaybackPreemptionMonitor.isGlobalAudioBusy())
            }
        }
        .onDisappear {
            player.onFirstProgress = nil
            player.onDidPlayToEnd = nil
            player.stop(keepSession: VoicePlaybackPreemptionMonitor.isGlobalAudioBusy())
        }
    }

    private func toggleTranscript() {
        withAnimation(reduceMotion ? nil : .spring(response: 0.30, dampingFraction: 0.84)) {
            interaction.toggleTranscript(rowID: rowID)
        }
    }

    private func toggle() {
        let oldNotice = notice
        defer {
            if oldNotice != notice { ChatTimelineRowLayoutInvalidation.markRowDirty(rowID) }
        }
        guard !VoicePlaybackPreemptionMonitor.isGlobalAudioBusy() else {
            notice = "请先结束通话或朗读"
            return
        }
        guard let url = IOSConversationBlobResolver.isBlobURL(clip.url.absoluteString)
            ? IOSConversationBlobResolver.resolvedFileURL(from: clip.url.absoluteString) : clip.url,
              url.isFileURL, FileManager.default.fileExists(atPath: url.path) else {
            notice = "音频不可用，可转文字查看原文"
            return
        }
        notice = nil
        if Self.active !== player { Self.active?.stop(keepSession: true) }
        Self.active = player
        player.toggle(url: url, fallbackDuration: Double(clip.seconds))
        if player.isPlaying {
            VoicePlaybackPreemptionMonitor.shared.armIfPlaying(player)
        }
    }
}

/// Only the validated ID (never the supplied HTML or arbitrary query parameters)
/// is forwarded to the official player. Keep the original URL for the external link.
struct ChatYouTubeVideo: Equatable, Sendable {
    let id: String
    let original: URL
    let start: Int?

    init?(_ raw: String) {
        guard let url = ChatMediaURL.external(raw), url.user == nil, url.password == nil,
              url.port == nil, let host = url.host?.lowercased(),
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        let path = components.percentEncodedPath.split(separator: "/")
        let query = components.queryItems ?? []
        let candidate: String
        switch host {
        case "youtu.be", "www.youtu.be":
            guard path.count == 1 else { return nil }
            candidate = String(path[0])
        case "youtube.com", "www.youtube.com", "m.youtube.com", "music.youtube.com",
             "youtube-nocookie.com", "www.youtube-nocookie.com":
            if path == ["watch"], let value = query.first(where: { $0.name == "v" })?.value {
                candidate = value
            } else if path.count == 2, ["shorts", "embed", "live"].contains(path[0]) {
                candidate = String(path[1])
            } else { return nil }
        default: return nil
        }
        guard candidate.utf8.count == 11, candidate.allSatisfy({
            $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_")
        }) else { return nil }
        id = candidate
        original = url
        let seconds = query.first { $0.name == "start" || $0.name == "t" }?.value
        start = seconds.flatMap { Int($0.hasSuffix("s") ? String($0.dropLast()) : $0) }.flatMap { $0 > 0 ? $0 : nil }
    }

    func request(bundleID: String?) -> URLRequest? {
        guard let bundleID, !bundleID.isEmpty else { return nil }
        let offset = start.map { "&start=\($0)" } ?? ""
        guard let url = URL(string: "https://www.youtube.com/embed/\(id)?playsinline=1\(offset)") else { return nil }
        var request = URLRequest(url: url)
        request.setValue("https://\(bundleID.lowercased())", forHTTPHeaderField: "Referer")
        return request
    }
}

/// Leave failed/forbidden embeds in YouTube's own UI, with a persistent escape link.
/// At narrow widths only the link fits the 200 x 200 minimum viewport requirement.
private struct ChatYouTubeCard: View {
    let video: ChatYouTubeVideo
    let title: String
    @State private var loadFailed = false
    @State private var visible = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let request = video.request(bundleID: Bundle.main.bundleIdentifier) {
                ViewThatFits(in: .horizontal) {
                    Color.clear
                        .aspectRatio(16 / 9, contentMode: .fit)
                        .frame(minWidth: 200, maxWidth: .infinity, minHeight: 200)
                        .overlay {
                            if loadFailed {
                                Button("加载失败，点按重试") { loadFailed = false }
                                    .font(.subheadline).foregroundStyle(AmberTheme.muted)
                            } else if visible {
                                ChatYouTubePlayer(request: request, original: video.original, loadFailed: $loadFailed)
                            }
                        }
                        // Keep the entire official player inside the rounded surround.
                        .padding(max(8, ceil(AmberTheme.radiusXLarge / 3)))
                        .background(
                            loadFailed ? AmberTheme.surface2 : Color.black,
                            in: RoundedRectangle(cornerRadius: AmberTheme.radiusXLarge, style: .continuous)
                        )
                        .onGeometryChange(for: Bool.self) { proxy in
                            guard let bounds = proxy.bounds(of: .scrollView(axis: .vertical)) else { return true }
                            return bounds.intersects(CGRect(origin: .zero, size: proxy.size))
                        } action: { visible = $0 }
                    Color.clear.frame(width: 0, height: 0)
                }
            }
            Link(destination: video.original) {
                Label("在 YouTube 打开", systemImage: "arrow.up.right")
                    .accessibilityLabel("在 YouTube 打开\(title)")
                    .font(.caption).lineLimit(2)
            }
            .foregroundStyle(AmberTheme.accent)
        }
    }
}

struct ChatYouTubePlayer: UIViewRepresentable {
    var agent = false
    let request: URLRequest
    let original: URL
    @Environment(\.openURL) private var openURL
    @Binding var loadFailed: Bool

    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.allowsInlineMediaPlayback = true
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        configuration.mediaTypesRequiringUserActionForPlayback = agent ? [] : .all
        let content = configuration.userContentController
        content.add(context.coordinator, name: "amberVideo")
        content.addUserScript(WKUserScript(source: """
        document.addEventListener('play', () => window.webkit.messageHandlers.amberVideo.postMessage('play'), true);
        """, injectionTime: .atDocumentStart, forMainFrameOnly: false))
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.scrollView.isScrollEnabled = false
        view.navigationDelegate = context.coordinator
        view.uiDelegate = context.coordinator
        AppAudioFocus.shared.register(view)
        if agent {
            AgentMediaPlayback.shared.web = view
            if AgentMediaPlayback.shared.paused { view.setAllMediaPlaybackSuspended(true) }
        }
        view.load(request)
        return view
    }

    func updateUIView(_ view: WKWebView, context: Context) {}

    static func dismantleUIView(_ view: WKWebView, coordinator: Coordinator) {
        view.configuration.userContentController.removeScriptMessageHandler(forName: "amberVideo")
        view.stopLoading()
        view.pauseAllMediaPlayback()
        _ = AppAudioFocus.shared.release(view)
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(loadFailed: $loadFailed) { openURL(original) }
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            guard let page = message.webView else { return }
            AppAudioFocus.shared.webStarted(page)
        }

        let loadFailed: Binding<Bool>
        let openOriginal: @MainActor () -> Void

        init(loadFailed: Binding<Bool>, openOriginal: @escaping @MainActor () -> Void) {
            self.loadFailed = loadFailed
            self.openOriginal = openOriginal
        }

        // The official player requests a new window for sign-in. Hand the video,
        // never the account URL or its parameters, to the same system route as the link.
        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                     for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
            if action.sourceFrame.isMainFrame, webView.url?.host == "www.youtube.com",
               let url = action.request.url, url.scheme == "https",
               url.host == "accounts.google.com", url.path == "/ServiceLogin" {
                openOriginal()
            }
            return nil
        }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            if action.targetFrame?.isMainFrame == false { return .allow }
            guard let url = action.request.url, url.scheme == "https",
                  url.host == "www.youtube.com", url.path.hasPrefix("/embed/") else { return .cancel }
            return .allow
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            if (error as? URLError)?.code != .cancelled { loadFailed.wrappedValue = true }
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            if (error as? URLError)?.code != .cancelled { loadFailed.wrappedValue = true }
        }
    }
}
