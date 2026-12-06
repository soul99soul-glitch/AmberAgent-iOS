import ImageIO
import SwiftUI
import UIKit
import UniformTypeIdentifiers

// MARK: - Four-State Custom Motion Avatar Contract

/// Four semantic states for user-imported animated/static persona avatars (Muse-style).
/// Persisted locally only (Application Support) and never uploaded to `/v2/soul`.
enum AmberPersonaMotionSlot: String, CaseIterable, Codable, Identifiable, Sendable {
    case idle
    case working
    case handoff
    case searching

    var id: String { rawValue }

    var displayTitle: String {
        switch self {
        case .idle: "待机小动作"
        case .working: "执行任务"
        case .handoff: "跨端接力"
        case .searching: "搜索寻物"
        }
    }

    var shortTitle: String {
        switch self {
        case .idle: "待机"
        case .working: "执行"
        case .handoff: "接力"
        case .searching: "搜索"
        }
    }

    var subtitle: String {
        switch self {
        case .idle: "平时静置第 1 帧，每 6–12 秒轻动一遍"
        case .working: "思考、生成、写代码与通用工具执行"
        case .handoff: "跨端接力、远端委派、传文件与看屏"
        case .searching: "联网搜索、查记忆、读文件与代码检索"
        }
    }

    var systemImage: String {
        switch self {
        case .idle: "eyes"
        case .working: "desktopcomputer"
        case .handoff: "figure.walk"
        case .searching: "magnifyingglass"
        }
    }

    /// Resolution fallback chain when a state slot is not configured.
    var fallbackChain: [Self] {
        switch self {
        case .idle: [.idle]
        case .working: [.working, .idle]
        case .handoff: [.handoff, .working, .idle]
        case .searching: [.searching, .working, .idle]
        }
    }

    /// Graceful fallback chain for legacy moods (`needsInput` / `blocked`) in custom GIF mode.
    static func fallbackChain(for mood: AmberAgentPersonaMood, requestedSlot: Self? = nil) -> [Self] {
        if let requestedSlot {
            if mood == .needsInput || mood == .blocked {
                return [.idle, .working]
            }
            return requestedSlot.fallbackChain
        }
        switch mood {
        case .idle:
            return [.idle]
        case .running:
            return [.working, .idle]
        case .needsInput, .blocked:
            return [.idle, .working]
        }
    }

    /// Routes live conversation/tool signals to one of the four custom motion slots.
    static func resolve(
        mood: AmberAgentPersonaMood,
        activeToolName: String? = nil,
        activeToolTitle: String? = nil,
        projectedToolSlot: Self? = nil,
        isCrossDeviceHandoff: Bool = false,
        isWebBrowsing: Bool = false
    ) -> Self {
        switch mood {
        case .needsInput, .blocked:
            return .idle
        case .idle:
            if isCrossDeviceHandoff { return .handoff }
            if isWebBrowsing { return .searching }
            if let tool = activeToolName, let classified = classifyTool(name: tool, title: activeToolTitle) {
                return classified
            }
            return .idle
        case .running:
            if isCrossDeviceHandoff { return .handoff }
            let toolSlot = projectedToolSlot ?? classifyTool(name: activeToolName, title: activeToolTitle)
            if toolSlot == .handoff { return .handoff }
            if isWebBrowsing { return .searching }
            return toolSlot ?? .working
        }
    }

    /// Fallback routing when only `ChatActivityIslandState` is available (previews / standalone callers).
    static func resolve(
        from presentation: ChatIslandPresentation,
        backgroundRunningCount: Int = 0,
        isGenerating: Bool = false
    ) -> Self {
        let state = presentation.displayedState
        if state.kind == .awaitingUser || presentation.isTerminalHold || state.tint == .red {
            return .idle
        }
        if state.kind == .tool {
            if let classified = classifyTool(name: nil, title: state.title) {
                return classified
            }
            if state.systemImage == "magnifyingglass"
                || state.systemImage.hasPrefix("globe")
                || state.systemImage == "doc.text.magnifyingglass" {
                return .searching
            }
            if state.systemImage.contains("laptopcomputer")
                || state.systemImage.contains("iphone")
                || state.systemImage.contains("ipad")
                || state.systemImage.contains("arrow.triangle.2.circlepath")
                || state.systemImage.contains("paperplane") {
                return .handoff
            }
            return .working
        }
        if state.isActive || isGenerating || backgroundRunningCount > 0 {
            return .working
        }
        return .idle
    }

    static func classifyTool(name: String?, title: String? = nil, input: String? = nil) -> Self? {
        let normalizedName = (name ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let normalizedTitle = (title ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()

        if !normalizedName.isEmpty {
            if isHandoffToolName(normalizedName) {
                return .handoff
            }
            if isSearchingToolName(normalizedName) {
                return .searching
            }
            if normalizedName == "memory_tool",
               let input, let args = ChatToolCallParsing.jsonObject(input) {
                let action = ((args["action"] ?? args["operation"] ?? args["op"]) as? String ?? "list").lowercased()
                if ["list", "read", "search", "query", "wiki_read", "wiki_search", "wiki_history"].contains(action) {
                    return .searching
                }
            }
        }

        if !normalizedTitle.isEmpty {
            if normalizedTitle.contains("接力")
                || normalizedTitle.contains("委派")
                || normalizedTitle.contains("跨端")
                || normalizedTitle.contains("跨设备")
                || normalizedTitle.contains("远端屏幕")
                || normalizedTitle.contains("看屏")
                || normalizedTitle.contains("传文件")
                || normalizedTitle.contains("其他设备")
                || normalizedTitle.contains("其他终端")
                || normalizedTitle.contains("handoff")
                || normalizedTitle.contains("delegate") {
                return .handoff
            }
            if normalizedTitle.contains("搜索")
                || normalizedTitle.contains("查找")
                || normalizedTitle.contains("检索")
                || normalizedTitle.contains("浏览网页")
                || normalizedTitle.contains("读取网页")
                || normalizedTitle.contains("读取文件")
                || normalizedTitle.contains("读取工作区")
                || normalizedTitle.contains("查记忆")
                || normalizedTitle.contains("搜邮件")
                || normalizedTitle.contains("搜日程")
                || normalizedTitle.contains("search") {
                return .searching
            }
        }
        return normalizedName.isEmpty ? nil : .working
    }

    private static func isHandoffToolName(_ name: String) -> Bool {
        if IOSRelayToolCatalog.toolNames.contains(name) { return true }
        let exact: Set<String> = [
            "handoff_to_device",
            "delegate_to",
            "delegate_to_device",
            "relay_send_to_device",
            "relay_to_device",
            "device_send_file",
            "device_call",
            "device_screen_snapshot",
            "device_screen_record",
            "remote_screen_snapshot",
            "remote_screen_record",
            "cross_device_handoff",
            "cross_device_delegate",
            "cross_device_relay",
        ]
        if exact.contains(name) { return true }
        let keywords = [
            "handoff",
            "delegate_to",
            "relay_send",
            "relay_to_device",
            "device_send_file",
            "device_call",
            "device_screen",
            "remote_screen",
            "cross_device",
        ]
        return keywords.contains { name.contains($0) }
    }

    private static func isSearchingToolName(_ name: String) -> Bool {
        if IOSWorkspaceToolCatalog.readToolNames.contains(name) { return true }
        let exact: Set<String> = [
            "web_search",
            "search",
            "tool_search",
            "memory_search",
            "memory_query",
            "memory_retrieve",
            "read_file",
            "file_search",
            "find_files",
            "list_files",
            "grep",
            "glob",
            "ripgrep",
            "scrape_web",
            "fetch_url",
            "web_fetch",
            "mail_search",
            "search_mail",
            "calendar_search",
            "search_calendar",
            "notes_search",
            "search_notes",
            "code_search",
            "search_code",
            "workspace_search",
        ]
        if exact.contains(name) { return true }
        let keywords = [
            "search",
            "memory_query",
            "read_file",
            "file_read",
            "grep",
            "glob",
            "fetch_url",
            "scrape_web",
            "web_fetch",
            "browse_web",
            "lookup",
        ]
        return keywords.contains { name.contains($0) }
    }
}

/// Snapshot passed from `ChatView` into the top bar so avatar mood and 4-state slot update cleanly.
struct AmberPersonaAvatarRuntimeState: Equatable, Sendable {
    let mood: AmberAgentPersonaMood
    let motionSlot: AmberPersonaMotionSlot
}

// MARK: - Persisted Local Slot Manifest

struct AmberPersonaMotionSlotRecord: Codable, Equatable, Sendable {
    var slot: AmberPersonaMotionSlot
    var fileName: String
    var originalFileName: String?
    var frameCount: Int
    var totalDurationMs: Int
    var updatedAtMs: Int64
}

struct AmberPersonaMotionManifest: Codable, Equatable, Sendable {
    var slots: [String: AmberPersonaMotionSlotRecord]
    var updatedAtMs: Int64

    init(slots: [String: AmberPersonaMotionSlotRecord] = [:], updatedAtMs: Int64 = 0) {
        self.slots = slots
        self.updatedAtMs = updatedAtMs
    }
}

// MARK: - Muse Idle Rhythm Policy

enum AmberPersonaIdleRhythmPolicy {
    static let minPauseSeconds: TimeInterval = 6.0
    static let maxPauseSeconds: TimeInterval = 12.0
    static let stateCrossfadeSeconds: Double = 0.15

    /// Maps a unit random value in `[0, 1]` to a calm Muse-style idle rest interval (`6–12s`).
    static func restDurationSeconds(randomUnit: Double = Double.random(in: 0...1)) -> TimeInterval {
        let clamped = min(max(randomUnit, 0), 1)
        return minPauseSeconds + (maxPauseSeconds - minPauseSeconds) * clamped
    }
}

// MARK: - ImageIO On-Demand Animated Image Decoder (Zero Bulk Frame Decoding)

struct AmberAnimatedImageMetadata: Equatable, Sendable {
    let frameCount: Int
    /// Native per-frame durations in milliseconds (respects GIF 40–500ms variable delays).
    let frameDelaysMs: [Int]
    let totalDurationMs: Int

    var isAnimated: Bool { frameCount > 1 }
}

enum AmberAnimatedImageDecoder {
    /// Standard GIF/APNG/WebP fallback when a frame omits or zeroes its delay (< 16ms).
    static let fallbackZeroDelayMs = 100
    /// Minimum respected native delay (16ms ≈ 60fps; preserves 40–500ms GIF timings untouched).
    static let minimumNativeDelayMs = 16
    /// Upper sanity cap for a single frame delay to guard against malformed metadata.
    static let maximumNativeDelayMs = 10_000

    static func preferredFileExtension(for source: CGImageSource) -> String {
        if let typeID = CGImageSourceGetType(source) as String?,
           let utType = UTType(typeID) {
            if utType.conforms(to: .gif) { return "gif" }
            if utType.conforms(to: .webP) { return "webp" }
            if utType.conforms(to: .png) { return "png" }
            if utType.conforms(to: .heic) { return "heic" }
            if utType.conforms(to: .jpeg) { return "jpg" }
            if let ext = utType.preferredFilenameExtension, !ext.isEmpty {
                return ext.lowercased()
            }
        }
        return "img"
    }

    static func imageSource(data: Data) -> CGImageSource? {
        CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary)
    }

    static func imageSource(url: URL) -> CGImageSource? {
        CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary)
    }

    static func inspectMetadata(source: CGImageSource) -> AmberAnimatedImageMetadata? {
        let count = CGImageSourceGetCount(source)
        guard count > 0 else { return nil }
        var delays: [Int] = []
        delays.reserveCapacity(count)
        var total = 0
        for index in 0..<count {
            guard !Task.isCancelled else { return nil }
            let delay = frameDelayMs(in: source, at: index)
            delays.append(delay)
            total += delay
        }
        return AmberAnimatedImageMetadata(
            frameCount: count,
            frameDelaysMs: delays,
            totalDurationMs: total
        )
    }

    /// Reads native per-frame delay in milliseconds for GIF, APNG, or animated WebP.
    static func frameDelayMs(in source: CGImageSource, at index: Int) -> Int {
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any] else {
            return fallbackZeroDelayMs
        }

        let rawSeconds: Double? = {
            if let gif = properties[kCGImagePropertyGIFDictionary] as? [CFString: Any] {
                if let unclamped = numberValue(gif[kCGImagePropertyGIFUnclampedDelayTime]), unclamped > 0 {
                    return unclamped
                }
                if let clamped = numberValue(gif[kCGImagePropertyGIFDelayTime]), clamped > 0 {
                    return clamped
                }
            }
            if let png = properties[kCGImagePropertyPNGDictionary] as? [CFString: Any] {
                if let unclamped = numberValue(png[kCGImagePropertyAPNGUnclampedDelayTime]), unclamped > 0 {
                    return unclamped
                }
                if let clamped = numberValue(png[kCGImagePropertyAPNGDelayTime]), clamped > 0 {
                    return clamped
                }
            }
            if let webp = properties[kCGImagePropertyWebPDictionary] as? [CFString: Any] {
                if let unclamped = numberValue(webp[kCGImagePropertyWebPUnclampedDelayTime]), unclamped > 0 {
                    return unclamped
                }
                if let clamped = numberValue(webp[kCGImagePropertyWebPDelayTime]), clamped > 0 {
                    return clamped
                }
            }
            return nil
        }()

        guard let rawSeconds, rawSeconds.isFinite else {
            return fallbackZeroDelayMs
        }
        let ms = Int(min((rawSeconds * 1000.0).rounded(), Double(maximumNativeDelayMs)))
        if ms < minimumNativeDelayMs {
            return fallbackZeroDelayMs
        }
        return ms
    }

    static func decodeThumbnail(
        from source: CGImageSource,
        at index: Int,
        maxPixelSize: Int
    ) -> UIImage? {
        let clampedPixels = max(64, min(maxPixelSize, 320))
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: clampedPixels,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCache: false,
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, index, options as CFDictionary) else {
            return nil
        }
        return UIImage(cgImage: cgImage)
    }

    static func decodeFirstFrameThumbnail(from url: URL, maxPixelSize: Int) -> UIImage? {
        guard let source = imageSource(url: url) else { return nil }
        return decodeThumbnail(from: source, at: 0, maxPixelSize: maxPixelSize)
    }

    private static func numberValue(_ raw: Any?) -> Double? {
        if let number = raw as? NSNumber {
            return number.doubleValue
        }
        if let double = raw as? Double {
            return double
        }
        return nil
    }
}

/// One source owned by the view's cancellable playback task. ImageIO work stays off the main actor.
private actor AmberPersonaFrameReader {
    private var source: CGImageSource?

    func open(url: URL) -> AmberAnimatedImageMetadata? {
        guard !Task.isCancelled,
              let source = AmberAnimatedImageDecoder.imageSource(url: url) else { return nil }
        self.source = source
        return AmberAnimatedImageDecoder.inspectMetadata(source: source)
    }

    func thumbnail(at index: Int, maxPixelSize: Int) -> UIImage? {
        guard !Task.isCancelled, let source else { return nil }
        return autoreleasepool {
            AmberAnimatedImageDecoder.decodeThumbnail(from: source, at: index, maxPixelSize: maxPixelSize)
        }
    }
}

struct AmberPersonaMotionAvatarView: View {
    let url: URL
    let firstFrame: UIImage
    let resolvedSlot: AmberPersonaMotionSlot
    let diameter: CGFloat
    let isPaused: Bool
    var immediateIdlePreviewToken: Int = 0

    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.displayScale) private var displayScale
    @State private var currentFrame: UIImage?
    @State private var currentFrameURL: URL?
    @State private var lastConsumedPreviewToken: Int = 0

    private struct PlaybackKey: Equatable {
        let url: URL
        let slot: AmberPersonaMotionSlot
        let isPaused: Bool
        let maxPixelSize: Int
        let idlePreviewToken: Int
    }

    var body: some View {
        let paused = isPaused || scenePhase != .active
        let imageDiameter = max(1, diameter - 2)
        let targetPixels = max(160, min(Int(ceil(diameter * displayScale)), 240))
        let playback = PlaybackKey(
            url: url,
            slot: resolvedSlot,
            isPaused: paused,
            maxPixelSize: targetPixels,
            idlePreviewToken: resolvedSlot == .idle ? immediateIdlePreviewToken : 0
        )
        let frame = paused || currentFrameURL != url ? firstFrame : currentFrame ?? firstFrame

        Group {
            Image(uiImage: frame)
                .resizable()
                .scaledToFill()
                .frame(width: imageDiameter, height: imageDiameter)
                .clipShape(Circle())
                .id(url)
                .transition(.opacity)
        }
        .animation(
            paused ? nil : .easeInOut(duration: AmberPersonaIdleRhythmPolicy.stateCrossfadeSeconds),
            value: url
        )
        .task(id: playback) {
            guard !Task.isCancelled else { return }
            currentFrame = nil
            guard !playback.isPaused else { return }
            try? await play(playback)
        }
    }

    private func play(_ playback: PlaybackKey) async throws {
        let reader = AmberPersonaFrameReader()
        guard let metadata = await reader.open(url: playback.url), metadata.isAnimated else { return }
        try Task.checkCancellation()
        currentFrameURL = playback.url

        let clock = ContinuousClock()
        var playImmediately = playback.slot == .idle && playback.idlePreviewToken != lastConsumedPreviewToken
        if playImmediately {
            lastConsumedPreviewToken = playback.idlePreviewToken
        }
        while !Task.isCancelled {
            if playback.slot == .idle && !playImmediately {
                try await clock.sleep(for: .seconds(AmberPersonaIdleRhythmPolicy.restDurationSeconds()))
            }
            playImmediately = false
            for index in 0..<metadata.frameCount {
                try Task.checkCancellation()
                let deadline = clock.now + .milliseconds(metadata.frameDelaysMs[index])
                let last = index + 1 == metadata.frameCount
                // Decode the next thumbnail during the current frame's visible interval.
                let nextFrame = last ? nil : await reader.thumbnail(at: index + 1, maxPixelSize: playback.maxPixelSize)
                try await clock.sleep(until: deadline)
                try Task.checkCancellation()
                if last || nextFrame != nil {
                    currentFrame = nextFrame
                }
            }
        }
    }
}
