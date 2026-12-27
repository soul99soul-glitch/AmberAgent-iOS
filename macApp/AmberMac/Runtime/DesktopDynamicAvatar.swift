import Foundation
import ImageIO
import Observation
import UniformTypeIdentifiers

enum DesktopAvatarSlot: String, CaseIterable, Identifiable, Sendable {
    case idle, working, handoff, searching

    var id: Self { self }

    var title: String {
        switch self {
        case .idle: "待机小动作"
        case .working: "执行任务"
        case .handoff: "跨端接力"
        case .searching: "搜索寻物"
        }
    }

    var fallback: [Self] {
        switch self {
        case .idle: [.idle]
        case .working: [.working, .idle]
        case .handoff, .searching: [self, .working, .idle]
        }
    }

    static func toolActivity(_ names: [String]) -> Self? {
        let normalized = names.map { $0.lowercased().replacingOccurrences(of: "-", with: "_") }
        if normalized.contains(where: { matches($0, handoffTools) }) { return .handoff }
        if normalized.contains(where: { matches($0, searchTools) }) { return .searching }
        return nil
    }

    private static func matches(_ name: String, _ tools: Set<String>) -> Bool {
        tools.contains(name) || tools.contains { name.hasSuffix("__" + $0) }
    }

    private static let handoffTools: Set<String> = [
        "handoff_to_device", "delegate_to", "relay_send_to_device", "send_to_device",
        "device_wake", "device_list", "device_send_file", "device_call",
        "device_screen_snapshot", "device_screen_record", "device_screen_peek", "relay_send_file",
        "relay_receive_item", "relay_list_inbox",
    ]
    private static let searchTools: Set<String> = [
        "web_search", "web_fetch", "search", "memory_search", "memory_query", "read_file", "file_search",
        "grep", "glob", "search_files", "search_mail", "mail_search", "email_search", "calendar_search",
        "search_calendar", "calendar_list", "code_search", "search_code", "notes_search",
        "local_memory_search", "local_history_search", "history_search", "local_mail_search", "local_mail_read",
        "local_calendar_list", "calendar_events", "list_events", "search_web", "exa_search", "exa_find_similar",
    ]
}

enum DesktopAvatarPlayback: Hashable, Sendable {
    case poster, idle, loop

    static func resolve(slot: DesktopAvatarSlot, canAnimate: Bool, preview: Bool) -> Self {
        guard canAnimate else { return .poster }
        return slot == .idle && !preview ? .idle : .loop
    }

    static let idleInterval = 6.0...12.0
}

/// Pure, clock-injected stabilizer shared in contract with iOS `AmberPersonaMotionStabilizer`
/// to prevent rapid GIF ping-pong across cross-device calls, tool chains, and inter-tool gaps.
struct DesktopAvatarStateStabilizer: Equatable, Sendable {
    struct Timing: Equatable, Sendable {
        let toolEntryDebounce: TimeInterval
        let minActiveDwell: TimeInterval
        let toolGapStickyHold: TimeInterval
        let idleExitDebounce: TimeInterval

        static let `default` = Timing(
            toolEntryDebounce: 0.40,
            minActiveDwell: 1.6,
            toolGapStickyHold: 1.6,
            idleExitDebounce: 0.30
        )
    }

    struct PendingTransition: Equatable, Sendable {
        let target: DesktopAvatarSlot
        let deadline: TimeInterval
    }

    let timing: Timing
    private(set) var displayedSlot: DesktopAvatarSlot
    private(set) var enteredDisplayedAt: TimeInterval
    private(set) var enteredWorkingDirectlyFromIdle: Bool
    private(set) var pending: PendingTransition?

    init(
        initialSlot: DesktopAvatarSlot = .idle,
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

    @discardableResult
    mutating func update(
        raw: DesktopAvatarSlot,
        isExplicitHandoff: Bool = false,
        immediateIdle: Bool = false,
        now: TimeInterval
    ) -> TimeInterval? {
        if let currentPending = pending, now + Self.clockEpsilon >= currentPending.deadline, currentPending.target == raw {
            commit(raw, now: now)
            return nil
        }
        if raw == displayedSlot {
            pending = nil
            return nil
        }
        if (isExplicitHandoff && raw == .handoff) || displayedSlot == .idle {
            commit(raw, now: now)
            return nil
        }
        if raw == .idle {
            if immediateIdle {
                commit(.idle, now: now)
                return nil
            }
            return schedulePending(target: .idle, deadline: now + timing.idleExitDebounce, now: now)
        }

        let dwellDeadline: TimeInterval
        if displayedSlot == .working && enteredWorkingDirectlyFromIdle {
            dwellDeadline = now
        } else {
            dwellDeadline = enteredDisplayedAt + timing.minActiveDwell
        }

        let transitionDelay: TimeInterval = ((displayedSlot == .handoff || displayedSlot == .searching) && raw == .working)
            ? timing.toolGapStickyHold
            : timing.toolEntryDebounce
        let targetDeadline = max(now + transitionDelay, dwellDeadline)
        return schedulePending(target: raw, deadline: targetDeadline, now: now)
    }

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
        target: DesktopAvatarSlot,
        deadline: TimeInterval,
        now: TimeInterval
    ) -> TimeInterval? {
        if let existing = pending, existing.target == target {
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

    private mutating func commit(_ next: DesktopAvatarSlot, now: TimeInterval) {
        let wasIdle = displayedSlot == .idle
        displayedSlot = next
        enteredDisplayedAt = now
        enteredWorkingDirectlyFromIdle = wasIdle && next == .working
        pending = nil
    }
}

struct DesktopAvatarAsset: Identifiable, Equatable, Sendable {
    let url: URL
    let id: UUID

    init(url: URL, id: UUID = UUID()) {
        self.url = url
        self.id = id
    }
}

/// Validate once before the editor, agent or persona importer commits the local copy.
struct DesktopAvatarImport: Sendable {
    let data: Data
    let poster: CGImage

    init(url: URL) throws {
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        let metadata = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard metadata.isRegularFile == true, let size = metadata.fileSize,
              size > 0, size <= 20 * 1024 * 1024 else { throw DesktopAvatarImportError.size }
        try self.init(data: Data(contentsOf: url))
    }

    init(data: Data) throws {
        guard !data.isEmpty, data.count <= 20 * 1024 * 1024 else { throw DesktopAvatarImportError.size }
        guard let image = DesktopAvatarFrames(data: data)?.image(at: 0) else {
            throw DesktopAvatarImportError.format
        }
        self.data = data
        self.poster = image
    }
}

@MainActor @Observable final class DesktopAvatarStore {
    static let shared = DesktopAvatarStore(directory: FileManager.default
        .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Amber/PersonaAvatars", isDirectory: true))

    private(set) var assets: [DesktopAvatarSlot: DesktopAvatarAsset] = [:]
    private(set) var importingSlots: Set<DesktopAvatarSlot> = []
    private let directory: URL

    init(directory: URL) {
        self.directory = directory
        for slot in DesktopAvatarSlot.allCases {
            let url = fileURL(for: slot)
            if FileManager.default.fileExists(atPath: url.path) {
                assets[slot] = DesktopAvatarAsset(url: url)
            }
        }
    }

    func asset(for slot: DesktopAvatarSlot) -> DesktopAvatarAsset? {
        slot.fallback.lazy.compactMap { self.assets[$0] }.first
    }

    func importImage(_ url: URL, into slot: DesktopAvatarSlot) async throws {
        guard importingSlots.insert(slot).inserted else { throw DesktopAvatarImportError.inProgress }
        defer { importingSlots.remove(slot) }
        let destination = fileURL(for: slot)
        try await Task.detached(priority: .userInitiated) {
            let data = try DesktopAvatarImport(url: url).data
            try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: destination, options: .atomic)
        }.value
        let previousAsset = assets[slot]
        assets[slot] = DesktopAvatarAsset(url: destination)
        if let previousAsset {
            Task { await DesktopAvatarDecoder.shared.evict(assetID: previousAsset.id) }
        }
    }

    func clear(_ slot: DesktopAvatarSlot) throws {
        guard !importingSlots.contains(slot) else { throw DesktopAvatarImportError.inProgress }
        do { try FileManager.default.removeItem(at: fileURL(for: slot)) }
        catch let error as CocoaError where error.code == .fileNoSuchFile {}
        let previousAsset = assets[slot]
        assets[slot] = nil
        if let previousAsset {
            Task { await DesktopAvatarDecoder.shared.evict(assetID: previousAsset.id) }
        }
    }

    private func fileURL(for slot: DesktopAvatarSlot) -> URL {
        directory.appendingPathComponent(slot.rawValue + ".image")
    }
}

private enum DesktopAvatarImportError: LocalizedError {
    case size, format, inProgress

    var errorDescription: String? {
        switch self {
        case .inProgress: "正在导入此状态的头像，请稍候。"
        case .size: "请选择不超过 20 MB 的图片文件。"
        case .format: "无法读取这张图片。请选择有效的 GIF、WebP、PNG 或静态图片。"
        }
    }
}

struct DesktopAvatarFrames {
    private let source: CGImageSource
    let count: Int

    init?(data: Data) {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let identifier = CGImageSourceGetType(source) as String?,
              UTType(identifier)?.conforms(to: .image) == true,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              (1...8192).contains(width), (1...8192).contains(height),
              width * height <= 40_000_000 else { return nil }
        self.source = source
        let animatedFormat = [UTType.gif.identifier, UTType.webP.identifier, UTType.png.identifier].contains(identifier)
        count = animatedFormat ? CGImageSourceGetCount(source) : 1
        guard count > 0 else { return nil }
    }

    func image(at index: Int) -> CGImage? {
        CGImageSourceCreateThumbnailAtIndex(source, index, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 200,
            kCGImageSourceShouldCache: false,
        ] as CFDictionary)
    }

    func delay(at index: Int) -> Double {
        let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any] ?? [:]
        for (dictionary, unclamped, clamped) in [
            (kCGImagePropertyGIFDictionary, kCGImagePropertyGIFUnclampedDelayTime, kCGImagePropertyGIFDelayTime),
            (kCGImagePropertyPNGDictionary, kCGImagePropertyAPNGUnclampedDelayTime, kCGImagePropertyAPNGDelayTime),
            (kCGImagePropertyWebPDictionary, kCGImagePropertyWebPUnclampedDelayTime, kCGImagePropertyWebPDelayTime),
        ] {
            guard let timing = properties[dictionary] as? [CFString: Any] else { continue }
            for key in [unclamped, clamped] {
                if let delay = timing[key] as? Double, delay.isFinite, delay > 0 { return delay }
            }
        }
        return 0.1
    }
}

actor DesktopAvatarDecoder {
    static let shared = DesktopAvatarDecoder()
    static let maxCachedAssets = 4
    static let maxCachedFramesPerAsset = 96

    private final class CachedAsset {
        let asset: DesktopAvatarAsset
        var source: DesktopAvatarFrames?
        var count: Int
        var images: [Int: CGImage] = [:]
        var delays: [Int: Double] = [:]

        init(asset: DesktopAvatarAsset, source: DesktopAvatarFrames?, count: Int, firstFrame: CGImage) {
            self.asset = asset
            self.source = source
            self.count = count
            self.images[0] = firstFrame
        }
    }

    private var cache: [UUID: CachedAsset] = [:]
    private var lruOrder: [UUID] = []
    private var diskLoadCountByAssetID: [UUID: Int] = [:]

    func prepare(_ asset: DesktopAvatarAsset, animate: Bool) -> (image: CGImage, count: Int)? {
        guard !Task.isCancelled else { return nil }
        if let cached = cache[asset.id], let first = cached.images[0] {
            touchLRU(asset.id)
            if animate, cached.count > 1, cached.source == nil, cached.images.count < min(cached.count, Self.maxCachedFramesPerAsset) {
                cached.source = loadFrames(for: asset)
            }
            return (first, cached.count)
        }

        guard let frames = loadFrames(for: asset), let firstFrame = frames.image(at: 0) else {
            return nil
        }
        let count = frames.count
        let entry = CachedAsset(
            asset: asset,
            source: (animate && count > 1) ? frames : nil,
            count: count,
            firstFrame: firstFrame
        )
        cache[asset.id] = entry
        touchLRU(asset.id)
        evictIfNeeded()
        return (firstFrame, count)
    }

    func frame(at index: Int, for asset: DesktopAvatarAsset) -> (image: CGImage?, delay: Double)? {
        guard !Task.isCancelled, let entry = cache[asset.id] else { return nil }
        touchLRU(asset.id)
        if let cachedImage = entry.images[index], let cachedDelay = entry.delays[index] {
            return (cachedImage, cachedDelay)
        }
        if entry.source == nil {
            entry.source = loadFrames(for: asset)
        }
        guard let source = entry.source else { return nil }
        let image = entry.images[index] ?? source.image(at: index)
        let delay = entry.delays[index] ?? source.delay(at: index)
        if let image, entry.images.count < Self.maxCachedFramesPerAsset {
            entry.images[index] = image
        }
        if entry.delays.count < Self.maxCachedFramesPerAsset {
            entry.delays[index] = delay
        }
        // Release CGImageSource once all frames of a bounded asset are cached in memory.
        if entry.images.count >= entry.count && entry.delays.count >= entry.count {
            entry.source = nil
        }
        return (image, delay)
    }

    func evict(assetID: UUID) {
        cache.removeValue(forKey: assetID)
        lruOrder.removeAll { $0 == assetID }
        diskLoadCountByAssetID.removeValue(forKey: assetID)
    }

    func clearAll() {
        cache.removeAll()
        lruOrder.removeAll()
    }

    func cachedAssetCount() -> Int {
        cache.count
    }

    func diskLoadCount(for assetID: UUID) -> Int {
        diskLoadCountByAssetID[assetID] ?? 0
    }

    private func loadFrames(for asset: DesktopAvatarAsset) -> DesktopAvatarFrames? {
        guard let data = try? Data(contentsOf: asset.url, options: .mappedIfSafe) else { return nil }
        diskLoadCountByAssetID[asset.id, default: 0] += 1
        return DesktopAvatarFrames(data: data)
    }

    private func touchLRU(_ id: UUID) {
        if let idx = lruOrder.firstIndex(of: id) {
            lruOrder.remove(at: idx)
        }
        lruOrder.append(id)
    }

    private func evictIfNeeded() {
        while lruOrder.count > Self.maxCachedAssets {
            let oldest = lruOrder.removeFirst()
            cache.removeValue(forKey: oldest)
        }
    }
}
