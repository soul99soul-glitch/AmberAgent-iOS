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
            // Internal tool-catalog discovery runs at the start of turns and should stay on `.working`
            // instead of flashing the `.searching` GIF before real work begins.
            if normalizedName == "tool_search" || normalizedName.hasSuffix("__tool_search") {
                return .working
            }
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

    var activePriority: Int {
        switch self {
        case .idle: 0
        case .working: 1
        case .searching: 2
        case .handoff: 3
        }
    }

    /// Resolves the highest-priority active slot across parallel tool invocations (`handoff > searching > working`).
    static func highestPriorityActiveSlot(
        for tools: [(name: String?, title: String?, input: String?)]
    ) -> Self? {
        var best: Self?
        for tool in tools {
            guard let classified = classifyTool(name: tool.name, title: tool.title, input: tool.input) else { continue }
            if best == nil || classified.activePriority > best!.activePriority {
                best = classified
                if best == .handoff { return .handoff }
            }
        }
        return best
    }

    /// Convenience overload when only tool names are available.
    static func highestPriorityActiveSlot(for toolNames: [String]) -> Self? {
        highestPriorityActiveSlot(for: toolNames.map { ($0, nil, nil) })
    }

    private static func isHandoffToolName(_ name: String) -> Bool {
        if IOSRelayToolCatalog.toolNames.contains(name) { return true }
        let exact: Set<String> = [
            "handoff_to_device",
            "delegate_to",
            "delegate_to_device",
            "relay_send_to_device",
            "relay_to_device",
            "send_to_device",
            "device_wake",
            "device_list",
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
            "send_to_device",
            "device_wake",
            "device_send_file",
            "device_call",
            "device_screen",
            "remote_screen",
            "cross_device",
        ]
        return keywords.contains { name.contains($0) }
    }

    private static func isSearchingToolName(_ name: String) -> Bool {
        if name == "tool_search" || name.hasSuffix("__tool_search") { return false }
        if IOSWorkspaceToolCatalog.readToolNames.contains(name) { return true }
        let exact: Set<String> = [
            "web_search",
            "search",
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

// MARK: - Four-State GIF Motion Stabilizer (Pure State Machine)

/// Pure, clock-injected stabilizer preventing high-frequency GIF ping-pong across
/// cross-device calls, parallel tools, and inter-tool LLM gaps.
struct AmberPersonaMotionStabilizer: Equatable, Sendable {
    struct Timing: Equatable, Sendable {
        /// Debounce when entering a specialized tool slot (`.working -> .handoff/.searching`).
        let toolEntryDebounce: TimeInterval
        /// Minimum dwell time once displayed on an active GIF before switching to another active GIF.
        let minActiveDwell: TimeInterval
        /// Sticky hold when `.handoff`/`.searching` temporarily drops to `.working` during tool gaps.
        let toolGapStickyHold: TimeInterval
        /// Crisp debounce when a run finishes and returns to `.idle` (bypasses minActiveDwell).
        let idleExitDebounce: TimeInterval

        static let `default` = Timing(
            toolEntryDebounce: 0.40,
            minActiveDwell: 1.6,
            toolGapStickyHold: 1.6,
            idleExitDebounce: 0.30
        )
    }

    struct PendingTransition: Equatable, Sendable {
        let target: AmberPersonaMotionSlot
        let deadline: TimeInterval
    }

    let timing: Timing
    private(set) var displayedSlot: AmberPersonaMotionSlot
    private(set) var enteredDisplayedAt: TimeInterval
    private(set) var enteredWorkingDirectlyFromIdle: Bool
    private(set) var pending: PendingTransition?

    init(
        initialSlot: AmberPersonaMotionSlot = .idle,
        now: TimeInterval = 0,
        timing: Timing = .default
    ) {
        self.timing = timing
        self.displayedSlot = initialSlot
        self.enteredDisplayedAt = now
        self.enteredWorkingDirectlyFromIdle = false
        self.pending = nil
    }

    private static let clockEpsilon: TimeInterval = 0.000_001

    /// Feeds the latest raw slot signal at monotonic timestamp `now`.
    /// Returns the deadline of any pending scheduled transition (`nil` if settled).
    @discardableResult
    mutating func update(
        raw: AmberPersonaMotionSlot,
        isExplicitHandoff: Bool = false,
        immediateIdle: Bool = false,
        now: TimeInterval
    ) -> TimeInterval? {
        // First flush any already-due pending transition if raw still agrees.
        if let currentPending = pending, now + Self.clockEpsilon >= currentPending.deadline, currentPending.target == raw {
            commit(raw, now: now)
            return nil
        }

        if raw == displayedSlot {
            pending = nil
            return nil
        }

        // 1. Explicit cross-device handoff/peek or `.idle -> active` transitions immediately.
        if (isExplicitHandoff && raw == .handoff) || displayedSlot == .idle {
            commit(raw, now: now)
            return nil
        }

        // 2. Run genuinely finished -> `.idle`: skip minActiveDwell, crisp ~300ms exit (or immediate for needsInput/blocked).
        if raw == .idle {
            if immediateIdle {
                commit(.idle, now: now)
                return nil
            }
            return schedulePending(target: .idle, deadline: now + timing.idleExitDebounce, now: now)
        }

        // 3. Active -> active transitions:
        let dwellDeadline: TimeInterval
        if displayedSlot == .working && enteredWorkingDirectlyFromIdle {
            // Initial `.idle -> .working` thinking phase may enter a specialized tool after debounce alone.
            dwellDeadline = now
        } else {
            dwellDeadline = enteredDisplayedAt + timing.minActiveDwell
        }

        let transitionDelay: TimeInterval
        if (displayedSlot == .handoff || displayedSlot == .searching) && raw == .working {
            // Sticky hold across brief inter-tool gaps when activeToolName momentarily becomes nil.
            transitionDelay = timing.toolGapStickyHold
        } else {
            transitionDelay = timing.toolEntryDebounce
        }

        let targetDeadline = max(now + transitionDelay, dwellDeadline)
        return schedulePending(target: raw, deadline: targetDeadline, now: now)
    }

    /// Advances the stabilizer when a scheduled wakeup fires at `now`.
    @discardableResult
    mutating func tick(now: TimeInterval) -> TimeInterval? {
        guard let currentPending = pending else { return nil }
        if now + Self.clockEpsilon >= currentPending.deadline {
            commit(currentPending.target, now: now)
            return nil
        }
        return currentPending.deadline
    }

    private mutating func schedulePending(
        target: AmberPersonaMotionSlot,
        deadline: TimeInterval,
        now: TimeInterval
    ) -> TimeInterval? {
        if let existing = pending, existing.target == target {
            // Preserve the original deadline so frequent SwiftUI evaluations never starve the transition.
            if now + Self.clockEpsilon >= existing.deadline {
                commit(target, now: now)
                return nil
            }
            return existing.deadline
        }
        if now + Self.clockEpsilon >= deadline {
            commit(target, now: now)
            return nil
        }
        pending = PendingTransition(target: target, deadline: deadline)
        return deadline
    }

    private mutating func commit(_ next: AmberPersonaMotionSlot, now: TimeInterval) {
        let wasIdle = displayedSlot == .idle
        displayedSlot = next
        enteredDisplayedAt = now
        enteredWorkingDirectlyFromIdle = wasIdle && next == .working
        pending = nil
    }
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
            kCGImageSourceShouldCacheImmediately: true,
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

/// Bounded 4-slot in-memory cache for downsampled (`160-240px`) motion avatar thumbnails and metadata.
/// Eliminates repeated `CGImageSourceCreateThumbnailAtIndex` hard decodes on every GIF loop and state switch,
/// while automatically releasing decoded frames on backgrounding or iOS memory warnings.
actor AmberPersonaMotionFrameCache {
    static let shared = AmberPersonaMotionFrameCache()

    static let maxSlotEntries = 2
    static let maxCachedFramesPerSlot = 96
    static let maxBytesPerSlot = 8 * 1024 * 1024
    static let maxTotalBytes = 16 * 1024 * 1024

    private struct CacheKey: Hashable {
        let url: URL
        let maxPixelSize: Int
    }

    private final class SlotEntry {
        let key: CacheKey
        let metadata: AmberAnimatedImageMetadata
        var source: CGImageSource?
        var frames: [Int: UIImage] = [:]
        var cachedBytes: Int = 0

        init(key: CacheKey, metadata: AmberAnimatedImageMetadata, source: CGImageSource?) {
            self.key = key
            self.metadata = metadata
            self.source = source
        }
    }

    private var entries: [CacheKey: SlotEntry] = [:]
    private var lruOrder: [CacheKey] = []
    private var decodeCountByURL: [URL: Int] = [:]
    private var observersInstalled = false

    init(installSystemObservers: Bool = true) {
        if installSystemObservers {
            Task { @MainActor [weak self] in
                guard let self else { return }
                await self.installObserversIfNeeded()
            }
        }
    }

    private func installObserversIfNeeded() {
        guard !observersInstalled else { return }
        observersInstalled = true
        let center = NotificationCenter.default
        center.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            Task { await self?.clearAll() }
        }
        center.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            Task { await self?.clearAll() }
        }
    }

    func metadata(for url: URL, maxPixelSize: Int) -> AmberAnimatedImageMetadata? {
        guard !Task.isCancelled else { return nil }
        let clampedPixels = max(96, min(maxPixelSize, 240))
        let key = CacheKey(url: url, maxPixelSize: clampedPixels)
        if let entry = entries[key] {
            touchLRU(key)
            return entry.metadata
        }
        guard let source = AmberAnimatedImageDecoder.imageSource(url: url),
              let metadata = AmberAnimatedImageDecoder.inspectMetadata(source: source) else {
            return nil
        }
        let entry = SlotEntry(key: key, metadata: metadata, source: source)
        entries[key] = entry
        touchLRU(key)
        evictIfNeeded()
        return metadata
    }

    func frame(for url: URL, at index: Int, maxPixelSize: Int) -> UIImage? {
        guard !Task.isCancelled else { return nil }
        let clampedPixels = max(96, min(maxPixelSize, 240))
        let key = CacheKey(url: url, maxPixelSize: clampedPixels)
        guard let entry = entries[key] else {
            guard metadata(for: url, maxPixelSize: clampedPixels) != nil,
                  let created = entries[key] else { return nil }
            return decodeAndStore(in: created, at: index)
        }
        touchLRU(key)
        if let cached = entry.frames[index] {
            return cached
        }
        return decodeAndStore(in: entry, at: index)
    }

    func invalidate(url: URL) {
        let matching = entries.keys.filter { $0.url == url }
        for key in matching {
            entries.removeValue(forKey: key)
            lruOrder.removeAll { $0 == key }
        }
        decodeCountByURL.removeValue(forKey: url)
    }

    func clearAll() {
        entries.removeAll()
        lruOrder.removeAll()
    }

    func cachedSlotCount() -> Int {
        entries.count
    }

    func decodeCount(for url: URL) -> Int {
        decodeCountByURL[url] ?? 0
    }

    private func decodeAndStore(in entry: SlotEntry, at index: Int) -> UIImage? {
        guard !Task.isCancelled else { return nil }
        if entry.source == nil {
            entry.source = AmberAnimatedImageDecoder.imageSource(url: entry.key.url)
        }
        guard let source = entry.source else { return nil }
        let image: UIImage? = autoreleasepool {
            AmberAnimatedImageDecoder.decodeThumbnail(
                from: source,
                at: index,
                maxPixelSize: entry.key.maxPixelSize
            )
        }
        decodeCountByURL[entry.key.url, default: 0] += 1
        guard let image else { return nil }
        let frameBytes: Int = {
            if let cg = image.cgImage {
                return max(1, cg.bytesPerRow * cg.height)
            }
            return entry.key.maxPixelSize * entry.key.maxPixelSize * 4
        }()
        if entry.frames.count < Self.maxCachedFramesPerSlot,
           entry.cachedBytes + frameBytes <= Self.maxBytesPerSlot {
            evictForTotalBudget(additionalBytes: frameBytes, preserving: entry.key)
            if totalCachedBytes() + frameBytes <= Self.maxTotalBytes {
                entry.frames[index] = image
                entry.cachedBytes += frameBytes
                // Once all frames of a bounded GIF are cached, drop CGImageSource to save memory.
                if entry.frames.count >= entry.metadata.frameCount {
                    entry.source = nil
                }
            }
        }
        return image
    }

    private func totalCachedBytes() -> Int {
        entries.values.reduce(0) { $0 + $1.cachedBytes }
    }

    private func evictForTotalBudget(additionalBytes: Int, preserving activeKey: CacheKey) {
        while totalCachedBytes() + additionalBytes > Self.maxTotalBytes {
            guard let victimKey = lruOrder.first(where: { $0 != activeKey }) else { break }
            lruOrder.removeAll { $0 == victimKey }
            entries.removeValue(forKey: victimKey)
        }
    }

    private func touchLRU(_ key: CacheKey) {
        if let existingIdx = lruOrder.firstIndex(of: key) {
            lruOrder.remove(at: existingIdx)
        }
        lruOrder.append(key)
    }

    private func evictIfNeeded() {
        while lruOrder.count > Self.maxSlotEntries {
            let evicted = lruOrder.removeFirst()
            entries.removeValue(forKey: evicted)
        }
    }
}

struct AmberPersonaMotionAvatarView: View {
    let url: URL
    let firstFrame: UIImage
    let resolvedSlot: AmberPersonaMotionSlot
    let diameter: CGFloat
    let isPaused: Bool
    var isScrollPaused: Bool = false
    var immediateIdlePreviewToken: Int = 0

    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.displayScale) private var displayScale
    @State private var currentFrame: UIImage?
    @State private var currentFrameURL: URL?
    @State private var lastConsumedPreviewToken: Int = 0

    private struct PlaybackKey: Equatable {
        let url: URL
        let slot: AmberPersonaMotionSlot
        let isHardPaused: Bool
        let isScrollPaused: Bool
        let maxPixelSize: Int
        let idlePreviewToken: Int
    }

    static func targetPixelSize(diameter: CGFloat, displayScale: CGFloat) -> Int {
        max(64, min(Int(ceil(diameter * max(displayScale, 1))), 240))
    }

    var body: some View {
        let hardPaused = isPaused || scenePhase != .active
        let paused = hardPaused || isScrollPaused
        let imageDiameter = max(1, diameter - 2)
        let targetPixels = Self.targetPixelSize(diameter: diameter, displayScale: displayScale)
        let playback = PlaybackKey(
            url: url,
            slot: resolvedSlot,
            isHardPaused: hardPaused,
            isScrollPaused: isScrollPaused,
            maxPixelSize: targetPixels,
            idlePreviewToken: resolvedSlot == .idle ? immediateIdlePreviewToken : 0
        )
        let frame = hardPaused || currentFrameURL != url ? firstFrame : currentFrame ?? firstFrame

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
            if playback.isHardPaused || currentFrameURL != playback.url {
                currentFrame = nil
            }
            guard !playback.isHardPaused, !playback.isScrollPaused else { return }
            try? await play(playback)
        }
    }

    private func play(_ playback: PlaybackKey) async throws {
        let cache = AmberPersonaMotionFrameCache.shared
        guard let metadata = await cache.metadata(for: playback.url, maxPixelSize: playback.maxPixelSize),
              metadata.isAnimated else { return }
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
                // Fetch the next frame from the 4-slot memory cache (decoding only once per frame).
                let nextFrame = last
                    ? nil
                    : await cache.frame(for: playback.url, at: index + 1, maxPixelSize: playback.maxPixelSize)
                try await clock.sleep(until: deadline)
                try Task.checkCancellation()
                if last || nextFrame != nil {
                    currentFrame = nextFrame
                }
            }
        }
    }
}
