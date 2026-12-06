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
        "handoff_to_device", "delegate_to", "relay_send_to_device", "device_send_file", "device_call",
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

struct DesktopAvatarAsset: Identifiable, Equatable, Sendable {
    let url: URL
    let id = UUID()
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
            let accessing = url.startAccessingSecurityScopedResource()
            defer { if accessing { url.stopAccessingSecurityScopedResource() } }
            let metadata = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard metadata.isRegularFile == true, let size = metadata.fileSize,
                  size > 0, size <= 20 * 1024 * 1024 else { throw DesktopAvatarImportError.size }
            let data = try Data(contentsOf: url)
            guard data.count <= 20 * 1024 * 1024 else { throw DesktopAvatarImportError.size }
            guard let frames = DesktopAvatarFrames(data: data), frames.image(at: 0) != nil else {
                throw DesktopAvatarImportError.format
            }
            try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: destination, options: .atomic)
        }.value
        assets[slot] = DesktopAvatarAsset(url: destination)
    }

    func clear(_ slot: DesktopAvatarSlot) throws {
        guard !importingSlots.contains(slot) else { throw DesktopAvatarImportError.inProgress }
        do { try FileManager.default.removeItem(at: fileURL(for: slot)) }
        catch let error as CocoaError where error.code == .fileNoSuchFile {}
        assets[slot] = nil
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
    private var asset: DesktopAvatarAsset?
    private var frames: DesktopAvatarFrames?
    private var firstFrame: CGImage?

    func prepare(_ asset: DesktopAvatarAsset, animate: Bool) -> (image: CGImage, count: Int)? {
        guard !Task.isCancelled else { return nil }
        if self.asset != asset {
            self.asset = asset
            frames = nil
            firstFrame = nil
        }
        if frames == nil, animate || firstFrame == nil,
           let data = try? Data(contentsOf: asset.url, options: .mappedIfSafe) {
            frames = DesktopAvatarFrames(data: data)
            if firstFrame == nil { firstFrame = frames?.image(at: 0) }
        }
        guard let firstFrame else { return nil }
        let count = frames?.count ?? 1
        if !animate || count <= 1 { frames = nil }
        return (firstFrame, count)
    }

    func frame(at index: Int, for asset: DesktopAvatarAsset) -> (image: CGImage?, delay: Double)? {
        guard !Task.isCancelled, self.asset == asset, let frames else { return nil }
        return (index == 0 ? firstFrame : frames.image(at: index), frames.delay(at: index))
    }
}
