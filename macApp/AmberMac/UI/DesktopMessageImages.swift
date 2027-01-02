import AppKit
import CryptoKit
import ImageIO
import SwiftUI

@MainActor
final class DesktopRemoteImageCache {
    struct Request: Equatable, Sendable {
        var width: CGFloat
        var height: CGFloat
        var scale: CGFloat
        var tile = false
    }

    private struct Decoded: @unchecked Sendable {
        let image: NSImage
        let cost: Int
    }

    static let shared = DesktopRemoteImageCache()
    private static let byteLimit = 96 * 1024 * 1024
    private let memoryCache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.totalCostLimit = byteLimit
        cache.countLimit = 128
        return cache
    }()
    private let sizes: NSCache<NSString, NSValue> = {
        let cache = NSCache<NSString, NSValue>()
        cache.countLimit = 128
        cache.totalCostLimit = 4 * 1024 * 1024
        return cache
    }()

    private var failedSizeProbes: Set<String> = []

    func knownSize(_ source: String) -> CGSize? {
        guard source.utf8.count <= 256 else { return nil }
        return sizes.object(forKey: source as NSString)?.sizeValue
    }

    func rememberSize(_ size: CGSize, for source: String) {
        guard size.width > 0, size.height > 0 else { return }
        if source.utf8.count <= 256 {
            failedSizeProbes.remove(source)
            sizes.setObject(NSValue(size: size), forKey: source as NSString, cost: 64)
            return
        }
        Task { [weak self] in
            let key = await Self.sizeCacheKey(for: source)
            await MainActor.run {
                self?.failedSizeProbes.remove(key)
                self?.sizes.setObject(NSValue(size: size), forKey: key as NSString, cost: 64)
            }
        }
    }

    /// Probes logical image dimensions (EXIF-rotated and DPI-normalized) off the main thread
    /// for local files, blobs, or inline data URLs. Never touches the network and negative-caches failures.
    func probeSizeAsync(for raw: String) async -> CGSize? {
        let key = await Self.sizeCacheKey(for: raw)
        guard !Task.isCancelled else { return nil }
        if let cached = sizes.object(forKey: key as NSString)?.sizeValue {
            return cached
        }
        if failedSizeProbes.contains(key) {
            return nil
        }
        let probed = await Self.probeLocalSizeOffMain(for: raw)
        guard !Task.isCancelled else { return nil }
        if let probed {
            sizes.setObject(NSValue(size: probed), forKey: key as NSString, cost: 64)
            return probed
        }
        // Only negative-cache local/data sources that actually failed; remote HTTP(S) waits for decode.
        if Self.isLocalOrInlineSource(raw) {
            if failedSizeProbes.count >= 512 {
                failedSizeProbes.removeAll(keepingCapacity: true)
            }
            failedSizeProbes.insert(key)
        }
        return nil
    }

    @concurrent nonisolated private static func sizeCacheKey(for source: String) async -> String {
        if source.utf8.count <= 256 {
            return source
        }
        let digest = SHA256.hash(data: Data(source.utf8))
        return Data(digest).base64EncodedString()
    }

    nonisolated private static func isLocalOrInlineSource(_ raw: String) -> Bool {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return false }
        if let url = URL(string: text), ["http", "https"].contains(url.scheme?.lowercased() ?? "") {
            return false
        }
        return true
    }

    nonisolated static func logicalSize(from properties: [CFString: Any]) -> CGSize? {
        guard let pixelW = properties[kCGImagePropertyPixelWidth] as? Int,
              let pixelH = properties[kCGImagePropertyPixelHeight] as? Int,
              pixelW > 0, pixelH > 0 else {
            return nil
        }
        let orientation = properties[kCGImagePropertyOrientation] as? Int ?? 1
        let rotated = (5...8).contains(orientation)
        let orientedW = CGFloat(rotated ? pixelH : pixelW)
        let orientedH = CGFloat(rotated ? pixelW : pixelH)
        let rawDpiW = (properties[kCGImagePropertyDPIWidth] as? Double) ?? 72.0
        let rawDpiH = (properties[kCGImagePropertyDPIHeight] as? Double) ?? 72.0
        let dpiW = rotated ? rawDpiH : rawDpiW
        let dpiH = rotated ? rawDpiW : rawDpiH
        let scaleW: CGFloat = (dpiW.isFinite && dpiW > 1) ? CGFloat(72.0 / dpiW) : 1.0
        let scaleH: CGFloat = (dpiH.isFinite && dpiH > 1) ? CGFloat(72.0 / dpiH) : 1.0
        let logicalW = max(1, (orientedW * scaleW).rounded())
        let logicalH = max(1, (orientedH * scaleH).rounded())
        return CGSize(width: logicalW, height: logicalH)
    }

    @concurrent nonisolated private static func probeLocalSizeOffMain(for raw: String) async -> CGSize? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, isLocalOrInlineSource(text) else { return nil }
        let imageSource: CGImageSource?
        if text.prefix(11).lowercased() == "data:image/", let comma = text.firstIndex(of: ",") {
            guard let inline = Data(base64Encoded: String(text[text.index(after: comma)...]), options: .ignoreUnknownCharacters) else {
                return nil
            }
            imageSource = CGImageSourceCreateWithData(inline as CFData, [kCGImageSourceShouldCache: false] as CFDictionary)
        } else if text.hasPrefix(DesktopConversationBlobResolver.schemePrefix) {
            guard let blobURL = DesktopConversationBlobResolver.resolvedFileURL(from: text) else { return nil }
            imageSource = CGImageSourceCreateWithURL(blobURL as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary)
        } else if text.hasPrefix(ChatGeneratedImageURL.scheme + "://image-generation/") {
            guard let localURL = ChatGeneratedImageURL.resolvedImageURL(from: text) else { return nil }
            imageSource = CGImageSourceCreateWithURL(localURL as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary)
        } else if let parsed = URL(string: text), parsed.isFileURL {
            imageSource = CGImageSourceCreateWithURL(parsed as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary)
        } else if text.hasPrefix("/") || text.hasPrefix("./") || text.hasPrefix("../") {
            imageSource = CGImageSourceCreateWithURL(URL(fileURLWithPath: text) as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary)
        } else {
            return nil
        }
        guard !Task.isCancelled,
              let imageSource,
              let props = CGImageSourceCopyPropertiesAtIndex(imageSource, 0, nil) as? [CFString: Any] else {
            return nil
        }
        return logicalSize(from: props)
    }

    private var inFlight: [String: (UUID, Task<Decoded?, Never>)] = [:]
    private var rejectedSearchKeys: Set<String> = []
    private var pendingCopy: UUID?

    private func cachedImage(for key: String) -> NSImage? {
        memoryCache.object(forKey: key as NSString)
    }

    func loadImage(from raw: String, request: Request? = nil) async -> NSImage? {
        await loadImageInternal(from: raw, request: request, validateSearchQuality: false)
    }

    /// Loads and validates a search reference image; returns `nil` when fetch fails, decode fails,
    /// dimensions/aspect ratio are unsuitable, or pixel sampling detects a blank/white/solid tile.
    func loadSearchImage(from raw: String, request: Request? = nil) async -> NSImage? {
        await loadImageInternal(from: raw, request: request, validateSearchQuality: true)
    }

    private func loadImageInternal(
        from raw: String,
        request: Request?,
        validateSearchQuality: Bool
    ) async -> NSImage? {
        let key = await Self.cacheKey(raw: raw, request: request, searchValidated: validateSearchQuality)
        guard !Task.isCancelled else { return nil }
        if validateSearchQuality && rejectedSearchKeys.contains(key) { return nil }
        if let cached = cachedImage(for: key) { return cached }
        if let (_, running) = inFlight[key] { return await running.value?.image }
        let token = UUID()
        let task = Task { await Self.decode(raw: raw, request: request, validateSearchQuality: validateSearchQuality) }
        inFlight[key] = (token, task)
        let result = await task.value
        if inFlight[key]?.0 == token {
            inFlight[key] = nil
            if let result, result.cost <= Self.byteLimit {
                memoryCache.setObject(result.image, forKey: key as NSString, cost: result.cost)
            } else if result == nil && validateSearchQuality && !Task.isCancelled {
                if rejectedSearchKeys.count >= 512 {
                    rejectedSearchKeys.removeAll(keepingCapacity: true)
                }
                rejectedSearchKeys.insert(key)
            }
        }
        return result?.image
    }

    func clear() {
        memoryCache.removeAllObjects()
        sizes.removeAllObjects()
        failedSizeProbes.removeAll()
        rejectedSearchKeys.removeAll()
        for (_, task) in inFlight.values { task.cancel() }
        inFlight.removeAll()
    }

    @concurrent nonisolated private static func cacheKey(
        raw: String,
        request: Request?,
        searchValidated: Bool = false
    ) async -> String {
        let digest = SHA256.hash(data: Data(raw.utf8))
        let mode = searchValidated ? ":search" : ""
        return Data(digest).base64EncodedString()
            + mode
            + (request.map { ":\($0.width):\($0.height):\($0.scale):\($0.tile)" } ?? ":original")
    }

    @concurrent nonisolated private static func decode(
        raw: String,
        request: Request?,
        validateSearchQuality: Bool = false
    ) async -> Decoded? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let data: Data
        if text.prefix(11).lowercased() == "data:image/", let comma = text.firstIndex(of: ",") {
            guard let inline = Data(base64Encoded: String(text[text.index(after: comma)...]), options: .ignoreUnknownCharacters) else { return nil }
            data = inline
        } else if let url = URL(string: text), ["http", "https"].contains(url.scheme?.lowercased() ?? "") {
            var fetch = URLRequest(url: url)
            fetch.timeoutInterval = 15
            guard let (remote, response) = try? await URLSession.shared.data(for: fetch),
                  let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                  remote.count <= 25 * 1024 * 1024 else { return nil }
            data = remote
        } else if text.hasPrefix(DesktopConversationBlobResolver.schemePrefix) {
            guard let blobURL = DesktopConversationBlobResolver.resolvedFileURL(from: text),
                  let local = try? Data(contentsOf: blobURL, options: .mappedIfSafe) else { return nil }
            data = local
        } else {
            let url: URL
            if text.hasPrefix(ChatGeneratedImageURL.scheme + "://image-generation/"),
               let local = ChatGeneratedImageURL.resolvedImageURL(from: text) { url = local }
            else if let parsed = URL(string: text), parsed.isFileURL { url = parsed }
            else if text.hasPrefix("/") || text.hasPrefix("./") || text.hasPrefix("../") {
                url = URL(fileURLWithPath: text)
            } else { return nil }
            guard let local = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
            data = local
        }
        guard !Task.isCancelled, let original = NSImage(data: data), original.size.width > 0, original.size.height > 0 else { return nil }
        let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary)
        let frames = source.map(CGImageSourceGetCount) ?? 1
        var originalPixelSize: (width: Int, height: Int)?
        var exifOrientation = 1
        var normalizedLogicalSize: CGSize?
        if let source,
           let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
           let width = props[kCGImagePropertyPixelWidth] as? Int,
           let height = props[kCGImagePropertyPixelHeight] as? Int,
           width > 0, height > 0 {
            exifOrientation = props[kCGImagePropertyOrientation] as? Int ?? 1
            let rotated = (5...8).contains(exifOrientation)
            originalPixelSize = rotated ? (height, width) : (width, height)
            normalizedLogicalSize = logicalSize(from: props)
            if validateSearchQuality,
               !DesktopSearchImageQualityEvaluator.isAcceptableDimensions(
                   width: originalPixelSize!.width,
                   height: originalPixelSize!.height
               ) {
                return nil
            }
        }
        let effectiveLogicalSize = normalizedLogicalSize ?? original.size

        if let request, let source, frames == 1, let originalPixelSize {
            let pixels = CGSize(width: originalPixelSize.width, height: originalPixelSize.height)
            let rendered = request.tile ? CGSize(width: request.width, height: request.height)
                : DesktopMessageImageView.fittedSize(for: effectiveLogicalSize, maxWidth: request.width, maxHeight: request.height)
            let factor = min(1, request.scale * max(rendered.width / pixels.width, rendered.height / pixels.height))
            let maxPixel = Int(ceil(max(pixels.width, pixels.height) * factor))
            if factor < 1, let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixel,
                kCGImageSourceShouldCacheImmediately: true,
            ] as CFDictionary) {
                if validateSearchQuality,
                   !DesktopSearchImageQualityEvaluator.isAcceptableSearchImage(
                       thumbnail,
                       pixelWidth: originalPixelSize.width,
                       pixelHeight: originalPixelSize.height
                   ) {
                    return nil
                }
                return Decoded(image: NSImage(cgImage: thumbnail, size: effectiveLogicalSize),
                    cost: decodedCost(width: thumbnail.width, height: thumbnail.height, frames: 1))
            }
        }
        if frames == 1, exifOrientation != 1, let source, let originalPixelSize {
            let maxPixel = max(originalPixelSize.width, originalPixelSize.height)
            if let transformed = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixel,
                kCGImageSourceShouldCacheImmediately: true,
            ] as CFDictionary) {
                if validateSearchQuality,
                   !DesktopSearchImageQualityEvaluator.isAcceptableSearchImage(
                       transformed,
                       pixelWidth: originalPixelSize.width,
                       pixelHeight: originalPixelSize.height
                   ) {
                    return nil
                }
                return Decoded(
                    image: NSImage(cgImage: transformed, size: effectiveLogicalSize),
                    cost: decodedCost(width: transformed.width, height: transformed.height, frames: 1)
                )
            }
        }
        let rep = original.representations.max { Double($0.pixelsWide) * Double($0.pixelsHigh) < Double($1.pixelsWide) * Double($1.pixelsHigh) }
        if validateSearchQuality {
            let pw = originalPixelSize?.width ?? rep?.pixelsWide ?? Int(original.size.width.rounded())
            let ph = originalPixelSize?.height ?? rep?.pixelsHigh ?? Int(original.size.height.rounded())
            guard DesktopSearchImageQualityEvaluator.isAcceptableDimensions(width: pw, height: ph) else {
                return nil
            }
            let cgImage = source.flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) }
                ?? original.cgImage(forProposedRect: nil, context: nil, hints: nil)
            if let cgImage,
               !DesktopSearchImageQualityEvaluator.isAcceptableSearchImage(cgImage, pixelWidth: pw, pixelHeight: ph) {
                return nil
            }
        }
        return Decoded(image: original, cost: max(data.count, decodedCost(width: rep?.pixelsWide ?? 0,
            height: rep?.pixelsHigh ?? 0, frames: frames)))
    }

    nonisolated private static func decodedCost(width: Int, height: Int, frames: Int) -> Int {
        Int(min(Double(Int32.max), max(0, Double(width) * Double(height) * 4 * Double(max(1, frames)))))
    }

    func copyImageToPasteboard(from raw: String, pasteboard: NSPasteboard = .general) async -> Bool {
        await copyMessageGroupToPasteboard(imageSources: [raw], text: nil, pasteboard: pasteboard)
    }

    /// Copies a user message group (all images in display order followed by verbatim text) into the pasteboard
    /// in a single write, preserving the changeCount race guard and refusing to report success if any image fails.
    func copyMessageGroupToPasteboard(
        imageSources: [String],
        text: String?,
        pasteboard: NSPasteboard = .general
    ) async -> Bool {
        let nonEmptyText: String? = (text?.isEmpty == false) ? text : nil
        guard !imageSources.isEmpty || nonEmptyText != nil else { return false }
        if imageSources.isEmpty, let nonEmptyText {
            pasteboard.clearContents()
            return pasteboard.setString(nonEmptyText, forType: .string)
        }
        let token = UUID()
        pendingCopy = token
        let previousChangeCount = pasteboard.changeCount
        var loadedImages: [NSImage] = []
        loadedImages.reserveCapacity(imageSources.count)
        for source in imageSources {
            guard let image = await loadImage(from: source),
                  pendingCopy == token, !Task.isCancelled,
                  pasteboard.changeCount == previousChangeCount else {
                return false
            }
            loadedImages.append(image)
        }
        var objects: [any NSPasteboardWriting] = loadedImages
        if let nonEmptyText {
            objects.append(nonEmptyText as NSString)
        }
        pasteboard.clearContents()
        return pasteboard.writeObjects(objects)
    }
}

@MainActor
final class DesktopMemoryPressureCoordinator {
    private let source: any DispatchSourceMemoryPressure

    init(workspace: DesktopWorkspace) {
        source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        source.setEventHandler { [weak workspace] in
            MainActor.assumeIsolated {
                DesktopRemoteImageCache.shared.clear()
                workspace?.evictInactiveConversations(keepingRecent: 0)
                Task { await DesktopAvatarDecoder.shared.clearAll() }
            }
        }
        source.resume()
    }

    deinit { source.cancel() }
}

struct DesktopMessageImageView: View {
    let image: DesktopMessageImage
    var maxWidth: CGFloat = 360
    var maxHeight: CGFloat = 240
    var alignment: Alignment = .leading

    init(image: DesktopMessageImage, maxWidth: CGFloat = 360, maxHeight: CGFloat = 240, alignment: Alignment = .leading) {
        self.image = image
        self.maxWidth = maxWidth
        self.maxHeight = maxHeight
        self.alignment = alignment
    }

    init(source: DesktopMessageImage, maxWidth: CGFloat = 360, maxHeight: CGFloat = 240, alignment: Alignment = .leading) {
        self.init(image: source, maxWidth: maxWidth, maxHeight: maxHeight, alignment: alignment)
    }

    @State private var showingPreview = false
    @Environment(\.openURL) private var openURL

    static let cornerRadius: CGFloat = 12

    /// Computes the exact aspect-fitted display size so the rounded-corner clip shape and border
    /// hug all 4 edges of the rendered image rather than an oversized outer container.
    nonisolated static func fittedSize(for imageSize: CGSize, maxWidth: CGFloat, maxHeight: CGFloat) -> CGSize {
        let clampedMaxW = max(96, maxWidth)
        let clampedMaxH = max(72, maxHeight)
        guard imageSize.width > 0, imageSize.height > 0 else {
            return CGSize(width: min(240, clampedMaxW), height: min(160, clampedMaxH))
        }
        let widthRatio = clampedMaxW / imageSize.width
        let heightRatio = clampedMaxH / imageSize.height
        let scale = min(1.0, min(widthRatio, heightRatio))
        let fittedW = max(min(clampedMaxW, 88), round(imageSize.width * scale))
        let fittedH = max(min(clampedMaxH, 66), round(imageSize.height * scale))
        return CGSize(width: fittedW, height: fittedH)
    }

    var body: some View {
        VStack(alignment: alignment == .trailing ? .trailing : .leading, spacing: 5) {
            Button {
                showingPreview = true
            } label: {
                DesktopMessageImageContent(
                    source: image.url,
                    maxWidth: maxWidth,
                    maxHeight: maxHeight
                )
            }
            .buttonStyle(.plain)
            .help(image.displayTitle)
            .accessibilityLabel(image.displayTitle)
            .accessibilityIdentifier("amber.chat.imageCard")

            HStack(spacing: 8) {
                if let name = (image.title ?? image.name)?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !name.isEmpty {
                    Text(name)
                        .font(.system(size: 11))
                        .foregroundStyle(DesktopTheme.inkSecondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                if let rawSource = image.sourceURL?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !rawSource.isEmpty,
                   let sourceURL = URL(string: rawSource) {
                    Button {
                        openURL(sourceURL)
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "link")
                                .font(.system(size: 9, weight: .semibold))
                            Text(sourceURL.host ?? "来源")
                                .font(.system(size: 10.5, weight: .medium))
                                .lineLimit(1)
                        }
                        .foregroundStyle(DesktopTheme.accent)
                    }
                    .buttonStyle(.plain)
                    .help(rawSource)
                }
            }
            .frame(maxWidth: maxWidth, alignment: alignment)
        }
        .sheet(isPresented: $showingPreview) {
            DesktopMessageImagePreview(images: [image], initialIndex: 0)
        }
    }
}

struct DesktopMessageImageGallery: View {
    let images: [DesktopMessageImage]
    var maxWidth: CGFloat = 520
    var alignment: Alignment = .leading

    @State private var selectedPreviewIndex: Int?
    @Environment(\.openURL) private var openURL

    var body: some View {
        if images.count == 1, let single = images.first {
            DesktopMessageImageView(
                image: single,
                maxWidth: min(360, maxWidth),
                maxHeight: 240,
                alignment: alignment
            )
        } else if images.count > 1 {
            let columnsCount = images.count == 2 ? 2 : min(3, max(2, Int(maxWidth / 168)))
            let spacing: CGFloat = 8
            let tileWidth = max(110, min(200, floor((min(maxWidth, 540) - CGFloat(columnsCount - 1) * spacing) / CGFloat(columnsCount))))
            let tileHeight = round(tileWidth * 0.78)
            let rows = stride(from: 0, to: images.count, by: columnsCount).map { start in
                Array(images.enumerated().dropFirst(start).prefix(columnsCount))
            }

            VStack(alignment: alignment == .trailing ? .trailing : .leading, spacing: spacing) {
                ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                    HStack(spacing: spacing) {
                        ForEach(row, id: \.offset) { index, item in
                            VStack(alignment: .leading, spacing: 4) {
                                Button {
                                    selectedPreviewIndex = index
                                } label: {
                                    DesktopMessageImageTile(
                                        source: item.url,
                                        width: tileWidth,
                                        height: tileHeight
                                    )
                                }
                                .buttonStyle(.plain)
                                .help(item.displayTitle)
                                .accessibilityLabel(item.displayTitle)
                                .accessibilityIdentifier("amber.chat.galleryTile.\(index)")

                                if let label = (item.title ?? item.name)?.trimmingCharacters(in: .whitespacesAndNewlines),
                                   !label.isEmpty {
                                    Text(label)
                                        .font(.system(size: 10.5))
                                        .foregroundStyle(DesktopTheme.inkSecondary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                        .frame(width: tileWidth, alignment: .leading)
                                }
                            }
                        }
                    }
                }
            }
            .sheet(
                isPresented: Binding(
                    get: { selectedPreviewIndex != nil },
                    set: { if !$0 { selectedPreviewIndex = nil } }
                )
            ) {
                DesktopMessageImagePreview(images: images, initialIndex: selectedPreviewIndex ?? 0)
            }
        }
    }
}

/// Compact horizontal strip + auto-collapsing summary bar for curated search reference images.
/// Silently removes any image that fails to load, is too small, has an extreme aspect ratio,
/// or is detected as a pure-white / blank / solid-color tile. Hides completely if 0 valid images remain.
struct DesktopSearchReferenceImagesView: View {
    let images: [DesktopMessageImage]
    let isStreaming: Bool
    let hasReplyText: Bool
    @Binding var manualExpanded: Bool?
    var maxWidth: CGFloat = 560

    private enum LoadState {
        case loading
        case valid(NSImage)
        case rejected
    }

    @Environment(\.displayScale) private var displayScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var statesByURL: [String: LoadState] = [:]
    @State private var hoveringHeader = false
    @State private var selectedPreviewIndex: Int?

    private static let tileWidth: CGFloat = 138
    private static let tileHeight: CGFloat = 92

    private var shouldAutoCollapse: Bool {
        !isStreaming || hasReplyText
    }

    private var isExpanded: Bool {
        manualExpanded ?? !shouldAutoCollapse
    }

    /// Items that are either valid or still loading (rejected items are silently stripped).
    private var visibleEntries: [(image: DesktopMessageImage, state: LoadState)] {
        images.compactMap { image in
            let state = statesByURL[image.url] ?? .loading
            if case .rejected = state { return nil }
            return (image, state)
        }
    }

    private var validEntries: [(image: DesktopMessageImage, nsImage: NSImage)] {
        images.compactMap { image in
            if case .valid(let nsImage) = statesByURL[image.url] {
                return (image, nsImage)
            }
            return nil
        }
    }

    private var hasAnyLoading: Bool {
        images.contains {
            if case .loading = (statesByURL[$0.url] ?? .loading) { return true }
            return false
        }
    }

    var body: some View {
        let visible = visibleEntries
        let valid = validEntries
        Group {
            if !visible.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    if isExpanded {
                        expandedView(visible: visible, valid: valid)
                    } else {
                        collapsedBar(displayCount: hasAnyLoading ? visible.count : valid.count, valid: valid)
                    }
                }
                .frame(maxWidth: maxWidth, alignment: .leading)
                .animation(reduceMotion ? nil : .smooth(duration: 0.22), value: manualExpanded)
                .sheet(
                    isPresented: Binding(
                        get: { selectedPreviewIndex != nil && !valid.isEmpty },
                        set: { if !$0 { selectedPreviewIndex = nil } }
                    )
                ) {
                    DesktopMessageImagePreview(
                        images: valid.map(\.image),
                        initialIndex: min(selectedPreviewIndex ?? 0, max(0, valid.count - 1))
                    )
                }
            }
        }
        .task(id: images.map(\.url)) {
            await loadAllImages()
        }
    }

    private func collapsedBar(displayCount: Int, valid: [(image: DesktopMessageImage, nsImage: NSImage)]) -> some View {
        Button {
            toggleExpanded()
        } label: {
            HStack(spacing: 8) {
                if !valid.isEmpty {
                    HStack(spacing: -5) {
                        ForEach(Array(valid.prefix(4).enumerated()), id: \.offset) { idx, item in
                            Image(nsImage: item.nsImage)
                                .resizable()
                                .interpolation(.high)
                                .scaledToFill()
                                .frame(width: 20, height: 20)
                                .clipShape(RoundedRectangle(cornerRadius: 4.5, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 4.5, style: .continuous)
                                        .stroke(DesktopTheme.paper, lineWidth: 1.25)
                                )
                                .zIndex(Double(4 - idx))
                        }
                    }
                } else {
                    Image(systemName: "photo.on.rectangle")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(DesktopTheme.inkTertiary)
                }

                Text("参考图片 · \(displayCount) 张")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(hoveringHeader ? DesktopTheme.ink : DesktopTheme.inkSecondary)
                    .lineLimit(1)

                Image(systemName: "chevron.right")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(DesktopTheme.inkTertiary)
            }
            .padding(.horizontal, 10)
            .frame(height: 30)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(hoveringHeader ? DesktopTheme.hover : DesktopTheme.paperDeep.opacity(0.62))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(DesktopTheme.hairline, lineWidth: 0.75)
            )
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hoveringHeader = $0 }
        .help("展开查看 \(displayCount) 张参考图片")
        .accessibilityLabel("展开参考图片，共 \(displayCount) 张")
        .accessibilityIdentifier("search-reference-images-collapsed")
    }

    private func expandedView(
        visible: [(image: DesktopMessageImage, state: LoadState)],
        valid: [(image: DesktopMessageImage, nsImage: NSImage)]
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                toggleExpanded()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "photo.on.rectangle")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(DesktopTheme.inkTertiary)
                    Text("参考图片 · \(visible.count) 张")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(hoveringHeader ? DesktopTheme.ink : DesktopTheme.inkSecondary)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(DesktopTheme.inkTertiary)
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { hoveringHeader = $0 }
            .help("收起参考图片")
            .accessibilityLabel("收起参考图片")

            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 8) {
                    ForEach(Array(visible.enumerated()), id: \.element.image.url) { _, entry in
                        searchTile(entry: entry, valid: valid)
                    }
                }
                .padding(.vertical, 1)
            }
            .frame(maxWidth: maxWidth, alignment: .leading)
        }
        .accessibilityIdentifier("search-reference-images-expanded")
    }

    @ViewBuilder
    private func searchTile(
        entry: (image: DesktopMessageImage, state: LoadState),
        valid: [(image: DesktopMessageImage, nsImage: NSImage)]
    ) -> some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        let caption = (entry.image.title ?? entry.image.name)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let validIdx = valid.firstIndex { $0.image.url == entry.image.url }

        VStack(alignment: .leading, spacing: 4) {
            Button {
                if let validIdx {
                    selectedPreviewIndex = validIdx
                }
            } label: {
                ZStack {
                    DesktopTheme.card
                    switch entry.state {
                    case .valid(let nsImage):
                        Image(nsImage: nsImage)
                            .resizable()
                            .interpolation(.high)
                            .scaledToFill()
                            .frame(width: Self.tileWidth, height: Self.tileHeight)
                            .clipped()
                    case .loading:
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(DesktopTheme.paperDeep.opacity(0.75))
                            .overlay {
                                ProgressView()
                                    .controlSize(.mini)
                                    .opacity(0.65)
                            }
                    case .rejected:
                        EmptyView()
                    }
                }
                .frame(width: Self.tileWidth, height: Self.tileHeight)
                .clipShape(shape)
                .overlay(shape.strokeBorder(DesktopTheme.hairlineStrong.opacity(0.85), lineWidth: 0.75))
            }
            .buttonStyle(.plain)
            .disabled(validIdx == nil)
            .help(entry.image.displayTitle)
            .accessibilityLabel(entry.image.displayTitle)

            if let caption, !caption.isEmpty {
                Text(caption)
                    .font(.system(size: 10.5))
                    .foregroundStyle(DesktopTheme.inkTertiary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(width: Self.tileWidth, alignment: .leading)
            }
        }
    }

    private func toggleExpanded() {
        let next = !isExpanded
        if reduceMotion {
            manualExpanded = next
        } else {
            withAnimation(.smooth(duration: 0.22)) {
                manualExpanded = next
            }
        }
    }

    private func loadAllImages() async {
        let urls = images.map(\.url)
        let activeSet = Set(urls)
        // Drop stale entries if the image list changed while keeping already-loaded ones.
        statesByURL = statesByURL.filter { activeSet.contains($0.key) }
        let pendingURLs = urls.filter { statesByURL[$0] == nil }
        guard !pendingURLs.isEmpty else { return }
        for url in pendingURLs {
            statesByURL[url] = .loading
        }
        let request = DesktopRemoteImageCache.Request(
            width: Self.tileWidth,
            height: Self.tileHeight,
            scale: displayScale,
            tile: true
        )
        await withTaskGroup(of: (String, NSImage?).self) { group in
            for url in pendingURLs {
                group.addTask {
                    let loaded = await DesktopRemoteImageCache.shared.loadSearchImage(from: url, request: request)
                    return (url, loaded)
                }
            }
            for await (url, loaded) in group {
                guard !Task.isCancelled else { return }
                if let loaded {
                    statesByURL[url] = .valid(loaded)
                } else {
                    statesByURL[url] = .rejected
                }
            }
        }
    }
}

private struct ImageLoadKey: Equatable {
    let source: String
    let request: DesktopRemoteImageCache.Request?
}

private struct DesktopMessageImageContent: View {
    let source: String
    var maxWidth: CGFloat = 360
    var maxHeight: CGFloat = 240

    var loadsOriginal = false
    @Environment(\.displayScale) private var displayScale
    @State private var loadedImage: NSImage?
    @State private var loadFailed = false

    private var request: DesktopRemoteImageCache.Request? {
        loadsOriginal ? nil : .init(width: maxWidth, height: maxHeight, scale: displayScale)
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: DesktopMessageImageView.cornerRadius, style: .continuous)
        Group {
            if let nsImage = loadedImage {
                let pixelSize = Self.logicalImageSize(nsImage)
                if loadsOriginal {
                    let fitted = DesktopUserImageLayout.aspectFitSize(
                        for: pixelSize,
                        maxWidth: maxWidth,
                        maxHeight: maxHeight,
                        allowUpscale: false
                    )
                    Image(nsImage: nsImage)
                        .resizable()
                        .interpolation(.high)
                        .scaledToFit()
                        .frame(width: fitted.width, height: fitted.height)
                        .clipShape(shape)
                        .overlay(shape.strokeBorder(DesktopTheme.hairlineStrong, lineWidth: 1))
                } else {
                    let fitted = DesktopMessageImageView.fittedSize(
                        for: pixelSize,
                        maxWidth: maxWidth,
                        maxHeight: maxHeight
                    )
                    Image(nsImage: nsImage)
                        .resizable()
                        .interpolation(.high)
                        .scaledToFill()
                        .frame(width: fitted.width, height: fitted.height)
                        .clipped()
                        .clipShape(shape)
                        .overlay(shape.strokeBorder(DesktopTheme.hairlineStrong, lineWidth: 1))
                }
            } else if loadFailed {
                HStack(spacing: 8) {
                    Image(systemName: "photo")
                        .foregroundStyle(DesktopTheme.inkSecondary)
                    Text("图片无法显示")
                        .font(.system(size: 12))
                        .foregroundStyle(DesktopTheme.inkSecondary)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
                .background(DesktopTheme.card, in: shape)
                .overlay(shape.strokeBorder(DesktopTheme.hairlineStrong, lineWidth: 1))
            } else {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text("正在加载图片…")
                        .font(.system(size: 12))
                        .foregroundStyle(DesktopTheme.inkSecondary)
                }
                .frame(width: placeholder.width, height: placeholder.height)
                .clipped()
                .background(DesktopTheme.card, in: shape)
                .overlay(shape.strokeBorder(DesktopTheme.hairlineStrong, lineWidth: 1))
            }
        }
        .task(id: ImageLoadKey(source: source, request: request)) {
            loadedImage = nil
            loadFailed = false
            let next = await DesktopRemoteImageCache.shared.loadImage(from: source, request: request)
            guard !Task.isCancelled else { return }
            if let next { DesktopRemoteImageCache.shared.rememberSize(Self.logicalImageSize(next), for: source) }
            loadedImage = next
            loadFailed = next == nil
        }
    }

    private var placeholder: CGSize {
        if !loadsOriginal, let size = DesktopRemoteImageCache.shared.knownSize(source) {
            return DesktopMessageImageView.fittedSize(for: size, maxWidth: maxWidth, maxHeight: maxHeight)
        }
        return CGSize(width: min(220, maxWidth), height: min(132, maxHeight))
    }

    private static func logicalImageSize(_ image: NSImage) -> CGSize {
        if let rep = image.representations.first, rep.pixelsWide > 0, rep.pixelsHigh > 0 {
            let w = image.size.width > 0 ? image.size.width : CGFloat(rep.pixelsWide)
            let h = image.size.height > 0 ? image.size.height : CGFloat(rep.pixelsHigh)
            return CGSize(width: w, height: h)
        }
        return image.size
    }
}

private struct DesktopMessageImageTile: View {
    let source: String
    let width: CGFloat
    let height: CGFloat

    @Environment(\.displayScale) private var displayScale
    @State private var loadedImage: NSImage?
    @State private var loadFailed = false

    private var request: DesktopRemoteImageCache.Request? {
        .init(width: width, height: height, scale: displayScale, tile: true)
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: DesktopMessageImageView.cornerRadius, style: .continuous)
        ZStack {
            DesktopTheme.card
            if let nsImage = loadedImage {
                Image(nsImage: nsImage)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFill()
                    .frame(width: width, height: height)
                    .clipped()
            } else if loadFailed {
                VStack(spacing: 6) {
                    Image(systemName: "photo")
                        .font(.system(size: 18))
                        .foregroundStyle(DesktopTheme.inkSecondary)
                    Text("无法显示")
                        .font(.system(size: 11))
                        .foregroundStyle(DesktopTheme.inkSecondary)
                }
            } else {
                ProgressView()
                    .controlSize(.small)
            }
        }
        .frame(width: width, height: height)
        .clipShape(shape)
        .overlay(shape.strokeBorder(DesktopTheme.hairlineStrong, lineWidth: 1))
        .task(id: ImageLoadKey(source: source, request: request)) {
            loadedImage = nil
            loadFailed = false
            let next = await DesktopRemoteImageCache.shared.loadImage(from: source, request: request)
            guard !Task.isCancelled else { return }
            loadedImage = next
            loadFailed = next == nil
        }
    }
}

enum DesktopMessageImageDisplayPolicy {
    private static let ordinaryImageExtensions: Set<String> = [
        "png", "jpg", "jpeg", "gif", "webp", "heic", "heif", "tiff", "tif", "bmp", "avif", "ico"
    ]

    private static let documentExtensions: Set<String> = [
        "pdf", "doc", "docx", "ppt", "pptx", "xls", "xlsx", "pages", "numbers", "key", "epub",
        "txt", "md", "markdown", "rtf", "csv", "tsv", "json", "yaml", "yml", "xml", "html", "htm",
        "toml", "ini", "cfg", "log", "sql",
        "swift", "kt", "kts", "java", "py", "js", "jsx", "ts", "tsx", "c", "h", "cpp", "hpp", "m", "mm", "rs", "go", "sh",
        "zip", "tar", "gz", "7z", "rar"
    ]

    nonisolated static func isDocumentFilename(_ name: String) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let normalized = trimmed.replacingOccurrences(
            of: #"\s*[（(][^()（）]*页[^()（）]*[）)]$"#,
            with: "",
            options: .regularExpression
        )
        let ext = (normalized as NSString).pathExtension.lowercased()
        guard !ext.isEmpty, !ordinaryImageExtensions.contains(ext) else { return false }
        return documentExtensions.contains(ext)
    }

    nonisolated static func visibleCaption(
        for image: DesktopMessageImage,
        hidesOrdinaryImageFilename: Bool
    ) -> String? {
        let raw = (image.title ?? image.name)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !raw.isEmpty else { return nil }
        guard hidesOrdinaryImageFilename else { return raw }
        return isDocumentFilename(raw) ? raw : nil
    }
}

/// Pure, aspect-ratio-preserving layout for a single user send's image group.
/// - Single image: full aspect ratio visible, border hugs image, zero cropping.
/// - Compatible multi-image row: true equal height computed from actual unclamped aspect ratios
///   (`slotSize == contentSize`, zero letterbox padding, total row width never exceeds `maxWidth`).
/// - Extreme ratios (e.g. ultra-wide banner > 3.2:1 or ultra-tall strip < 0.35:1) or narrow windows
///   where side-by-side placement would shrink height or any image width below readability (`72pt`)
///   wrap onto their own row in original order.
struct DesktopUserImageLayout: Equatable, Sendable {
    struct Item: Equatable, Sendable {
        let index: Int
        let slotSize: CGSize
        let contentSize: CGSize
        let isPlaceholder: Bool

        init(index: Int, slotSize: CGSize, contentSize: CGSize, isPlaceholder: Bool = false) {
            self.index = index
            self.slotSize = slotSize
            self.contentSize = contentSize
            self.isPlaceholder = isPlaceholder
        }
    }

    struct Row: Equatable, Sendable {
        let items: [Item]
        let height: CGFloat
    }

    let rows: [Row]
    let spacing: CGFloat

    static let defaultSpacing: CGFloat = 8
    static let fallbackPlaceholderSize = CGSize(width: 240, height: 180)
    static let compatibleRatioRange: ClosedRange<CGFloat> = 0.35...3.2
    static let minReadableSide: CGFloat = 72

    nonisolated static func aspectFitSize(
        for naturalSize: CGSize,
        maxWidth: CGFloat,
        maxHeight: CGFloat,
        allowUpscale: Bool = true
    ) -> CGSize {
        let safeMaxW = max(1, maxWidth)
        let safeMaxH = max(1, maxHeight)
        let size = (naturalSize.width > 0 && naturalSize.height > 0) ? naturalSize : fallbackPlaceholderSize
        let widthRatio = safeMaxW / size.width
        let heightRatio = safeMaxH / size.height
        var scale = min(widthRatio, heightRatio)
        if !allowUpscale {
            scale = min(1.0, scale)
        }
        return CGSize(
            width: max(1, min(safeMaxW, floor(size.width * scale))),
            height: max(1, min(safeMaxH, floor(size.height * scale)))
        )
    }

    nonisolated static func compute(
        sizes: [CGSize],
        maxWidth: CGFloat,
        maxSingleHeight: CGFloat = 280,
        spacing: CGFloat = defaultSpacing
    ) -> DesktopUserImageLayout {
        compute(
            sizes: sizes.map { ($0.width > 0 && $0.height > 0) ? $0 : nil },
            maxWidth: maxWidth,
            maxSingleHeight: maxSingleHeight,
            spacing: spacing
        )
    }

    nonisolated static func compute(
        sizes: [CGSize?],
        maxWidth: CGFloat,
        maxSingleHeight: CGFloat = 280,
        spacing: CGFloat = defaultSpacing
    ) -> DesktopUserImageLayout {
        guard !sizes.isEmpty else {
            return DesktopUserImageLayout(rows: [], spacing: spacing)
        }
        let availableWidth = max(120, floor(maxWidth))
        let entries: [(size: CGSize, isPlaceholder: Bool)] = sizes.map { maybe in
            if let size = maybe, size.width > 0, size.height > 0 {
                return (size, false)
            }
            return (fallbackPlaceholderSize, true)
        }

        if entries.count == 1 {
            let item = singleRowItem(
                index: 0,
                naturalSize: entries[0].size,
                isPlaceholder: entries[0].isPlaceholder,
                maxWidth: availableWidth,
                maxHeight: maxSingleHeight
            )
            return DesktopUserImageLayout(
                rows: [Row(items: [item], height: item.slotSize.height)],
                spacing: spacing
            )
        }

        var rows: [Row] = []
        var cursor = 0
        while cursor < entries.count {
            let remaining = entries.count - cursor
            if !isSideBySideCompatible(entries[cursor].size) {
                let item = singleRowItem(
                    index: cursor,
                    naturalSize: entries[cursor].size,
                    isPlaceholder: entries[cursor].isPlaceholder,
                    maxWidth: availableWidth,
                    maxHeight: min(240, maxSingleHeight)
                )
                rows.append(Row(items: [item], height: item.slotSize.height))
                cursor += 1
                continue
            }

            // Collect maximal run of consecutive side-by-side compatible images up to 3 (or 2+2 when exactly 4 remain).
            let maxRun = (remaining == 4 && canFormBalancedTwoByTwo(entries: entries, start: cursor, availableWidth: availableWidth, maxSingleHeight: maxSingleHeight, spacing: spacing))
                ? 2 : min(3, remaining)

            var chosenRow: Row?
            if maxRun >= 2 {
                for count in stride(from: maxRun, through: 2, by: -1) {
                    let indices = Array(cursor..<(cursor + count))
                    guard indices.allSatisfy({ isSideBySideCompatible(entries[$0].size) }) else { continue }
                    if let row = tryLayoutEqualHeightRow(
                        indices: indices,
                        entries: entries,
                        availableWidth: availableWidth,
                        maxSingleHeight: maxSingleHeight,
                        spacing: spacing
                    ) {
                        chosenRow = row
                        break
                    }
                }
            }

            if let row = chosenRow {
                rows.append(row)
                cursor += row.items.count
            } else {
                let item = singleRowItem(
                    index: cursor,
                    naturalSize: entries[cursor].size,
                    isPlaceholder: entries[cursor].isPlaceholder,
                    maxWidth: availableWidth,
                    maxHeight: min(240, maxSingleHeight)
                )
                rows.append(Row(items: [item], height: item.slotSize.height))
                cursor += 1
            }
        }
        return DesktopUserImageLayout(rows: rows, spacing: spacing)
    }

    nonisolated private static func isSideBySideCompatible(_ size: CGSize) -> Bool {
        guard size.width > 0, size.height > 0 else { return false }
        let ratio = size.width / size.height
        return compatibleRatioRange.contains(ratio)
    }

    nonisolated private static func canFormBalancedTwoByTwo(
        entries: [(size: CGSize, isPlaceholder: Bool)],
        start: Int,
        availableWidth: CGFloat,
        maxSingleHeight: CGFloat,
        spacing: CGFloat
    ) -> Bool {
        guard start + 4 <= entries.count else { return false }
        let firstPair = [start, start + 1]
        let secondPair = [start + 2, start + 3]
        guard (firstPair + secondPair).allSatisfy({ isSideBySideCompatible(entries[$0].size) }) else { return false }
        return tryLayoutEqualHeightRow(indices: firstPair, entries: entries, availableWidth: availableWidth, maxSingleHeight: maxSingleHeight, spacing: spacing) != nil
            && tryLayoutEqualHeightRow(indices: secondPair, entries: entries, availableWidth: availableWidth, maxSingleHeight: maxSingleHeight, spacing: spacing) != nil
    }

    nonisolated private static func singleRowItem(
        index: Int,
        naturalSize: CGSize,
        isPlaceholder: Bool,
        maxWidth: CGFloat,
        maxHeight: CGFloat
    ) -> Item {
        let fitted = aspectFitSize(for: naturalSize, maxWidth: maxWidth, maxHeight: maxHeight, allowUpscale: false)
        return Item(index: index, slotSize: fitted, contentSize: fitted, isPlaceholder: isPlaceholder)
    }

    nonisolated private static func tryLayoutEqualHeightRow(
        indices: [Int],
        entries: [(size: CGSize, isPlaceholder: Bool)],
        availableWidth: CGFloat,
        maxSingleHeight: CGFloat,
        spacing: CGFloat
    ) -> Row? {
        let count = indices.count
        guard count >= 2 else { return nil }
        let usableWidth = availableWidth - CGFloat(count - 1) * spacing
        guard usableWidth >= CGFloat(count) * minReadableSide else { return nil }

        let ratios = indices.map { entries[$0].size.width / entries[$0].size.height }
        let ratioSum = ratios.reduce(0, +)
        guard ratioSum > 0 else { return nil }

        let maxRowHeight = min(maxSingleHeight, count == 2 ? 210 : 172)
        let exactHeight = min(maxRowHeight, usableWidth / ratioSum)
        let rowHeight = floor(exactHeight)
        guard rowHeight >= minReadableSide else { return nil }

        var widths: [CGFloat] = []
        widths.reserveCapacity(count)
        for ratio in ratios {
            let w = floor(rowHeight * ratio)
            guard w >= minReadableSide else { return nil }
            widths.append(w)
        }
        guard widths.reduce(0, +) <= usableWidth + 0.01 else { return nil }

        let items: [Item] = indices.enumerated().map { offset, originalIndex in
            let size = CGSize(width: widths[offset], height: rowHeight)
            return Item(
                index: originalIndex,
                slotSize: size,
                contentSize: size,
                isPlaceholder: entries[originalIndex].isPlaceholder
            )
        }
        return Row(items: items, height: rowHeight)
    }
}

struct DesktopUserImageGroupView: View {
    let images: [DesktopMessageImage]
    var maxWidth: CGFloat = 500
    var alignment: Alignment = .trailing
    var hidesOrdinaryImageFilename: Bool = true

    @State private var measuredSizes: [Int: CGSize] = [:]
    @State private var selectedPreviewIndex: Int?

    private var resolvedSizes: [CGSize?] {
        images.indices.map { index in
            measuredSizes[index] ?? DesktopRemoteImageCache.shared.knownSize(images[index].url)
        }
    }

    var body: some View {
        let layout = DesktopUserImageLayout.compute(
            sizes: resolvedSizes,
            maxWidth: maxWidth
        )
        VStack(alignment: alignment == .trailing ? .trailing : .leading, spacing: layout.spacing) {
            ForEach(Array(layout.rows.enumerated()), id: \.offset) { _, row in
                HStack(alignment: .center, spacing: layout.spacing) {
                    ForEach(row.items, id: \.index) { item in
                        let image = images[item.index]
                        let caption = DesktopMessageImageDisplayPolicy.visibleCaption(
                            for: image,
                            hidesOrdinaryImageFilename: hidesOrdinaryImageFilename
                        )
                        VStack(alignment: alignment == .trailing ? .trailing : .leading, spacing: 4) {
                            Button {
                                selectedPreviewIndex = item.index
                            } label: {
                                DesktopUserImageSlotView(
                                    source: image.url,
                                    slotSize: item.slotSize,
                                    maxWidth: maxWidth,
                                    onMeasuredSize: { size in
                                        if measuredSizes[item.index] != size {
                                            measuredSizes[item.index] = size
                                        }
                                    }
                                )
                            }
                            .buttonStyle(.plain)
                            .help(caption ?? "查看大图")
                            .accessibilityLabel(caption ?? "图片 \(item.index + 1)")
                            .accessibilityIdentifier("amber.chat.userImage.\(item.index)")

                            if let caption {
                                Text(caption)
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(DesktopTheme.inkSecondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                    .frame(width: item.slotSize.width, alignment: .leading)
                            }
                        }
                    }
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("amber.chat.userImageGroup")
        .task(id: images) {
            let currentURLs = images.map(\.url)
            measuredSizes = measuredSizes.filter { $0.key < currentURLs.count }
            await withTaskGroup(of: (Int, CGSize?).self) { group in
                for (index, url) in currentURLs.enumerated() where measuredSizes[index] == nil {
                    group.addTask {
                        let size = await DesktopRemoteImageCache.shared.probeSizeAsync(for: url)
                        return (index, size)
                    }
                }
                for await (index, size) in group {
                    guard !Task.isCancelled else { return }
                    if let size, index < images.count, images[index].url == currentURLs[index],
                       measuredSizes[index] != size {
                        measuredSizes[index] = size
                    }
                }
            }
        }
        .sheet(
            isPresented: Binding(
                get: { selectedPreviewIndex != nil },
                set: { if !$0 { selectedPreviewIndex = nil } }
            )
        ) {
            DesktopMessageImagePreview(
                images: images,
                initialIndex: selectedPreviewIndex ?? 0,
                hidesOrdinaryImageFilename: hidesOrdinaryImageFilename,
                showsThumbnailStrip: true
            )
        }
    }
}

private struct UserImageDecodeKey: Equatable {
    let source: String
    let scale: CGFloat
}

private struct DesktopUserImageSlotView: View {
    let source: String
    let slotSize: CGSize
    let maxWidth: CGFloat
    let onMeasuredSize: (CGSize) -> Void

    @Environment(\.displayScale) private var displayScale
    @State private var loadedImage: NSImage?
    @State private var loadedSource: String?
    @State private var loadFailed = false

    private var decodeRequest: DesktopRemoteImageCache.Request {
        // Stable bucket independent of transient slotSize changes prevents resize flicker and remote double downloads.
        .init(width: 560, height: 560, scale: displayScale, tile: true)
    }

    private func cornerRadius(for size: CGSize) -> CGFloat {
        min(DesktopMessageImageView.cornerRadius, max(4, min(size.width, size.height) * 0.28))
    }

    var body: some View {
        Group {
            if let nsImage = loadedImage, loadedSource == source {
                let shape = RoundedRectangle(cornerRadius: cornerRadius(for: slotSize), style: .continuous)
                Image(nsImage: nsImage)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
                    .frame(width: slotSize.width, height: slotSize.height)
                    .clipShape(shape)
                    .overlay(shape.strokeBorder(DesktopTheme.hairlineStrong, lineWidth: 1))
                    .contentShape(Rectangle())
            } else if loadFailed {
                let failedSize = CGSize(
                    width: min(maxWidth, max(slotSize.width, 126)),
                    height: max(slotSize.height, 40)
                )
                let shape = RoundedRectangle(cornerRadius: cornerRadius(for: failedSize), style: .continuous)
                HStack(spacing: 6) {
                    Image(systemName: "photo")
                        .font(.system(size: 13))
                        .foregroundStyle(DesktopTheme.inkSecondary)
                    Text("图片无法显示")
                        .font(.system(size: 11.5))
                        .foregroundStyle(DesktopTheme.inkSecondary)
                        .lineLimit(1)
                }
                .padding(.horizontal, 10)
                .frame(width: failedSize.width, height: failedSize.height)
                .background(DesktopTheme.card, in: shape)
                .overlay(shape.strokeBorder(DesktopTheme.hairlineStrong, lineWidth: 1))
            } else {
                let loadingSize = CGSize(
                    width: min(maxWidth, max(slotSize.width, 120)),
                    height: max(slotSize.height, 44)
                )
                let shape = RoundedRectangle(cornerRadius: cornerRadius(for: loadingSize), style: .continuous)
                ZStack {
                    DesktopTheme.card
                    ProgressView()
                        .controlSize(.small)
                }
                .frame(width: loadingSize.width, height: loadingSize.height)
                .clipShape(shape)
                .overlay(shape.strokeBorder(DesktopTheme.hairlineStrong, lineWidth: 1))
            }
        }
        .task(id: UserImageDecodeKey(source: source, scale: displayScale)) {
            if loadedSource != source {
                loadedImage = nil
                loadedSource = nil
                loadFailed = false
            }
            let next = await DesktopRemoteImageCache.shared.loadImage(from: source, request: decodeRequest)
            guard !Task.isCancelled else { return }
            if let next {
                let measured = Self.logicalImageSize(next)
                DesktopRemoteImageCache.shared.rememberSize(measured, for: source)
                onMeasuredSize(measured)
                loadedImage = next
                loadedSource = source
                loadFailed = false
            } else {
                loadedImage = nil
                loadedSource = nil
                loadFailed = true
            }
        }
    }

    private static func logicalImageSize(_ image: NSImage) -> CGSize {
        if image.size.width > 0, image.size.height > 0 {
            return image.size
        }
        if let rep = image.representations.first, rep.pixelsWide > 0, rep.pixelsHigh > 0 {
            return CGSize(width: CGFloat(rep.pixelsWide), height: CGFloat(rep.pixelsHigh))
        }
        return DesktopUserImageLayout.fallbackPlaceholderSize
    }
}

struct DesktopMessageImagePreview: View {
    let images: [DesktopMessageImage]
    let hidesOrdinaryImageFilename: Bool
    let showsThumbnailStrip: Bool
    let onSelectionChange: ((Int) -> Void)?
    @State private var currentIndex: Int
    @State private var copied = false
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL

    init(
        images: [DesktopMessageImage],
        initialIndex: Int,
        hidesOrdinaryImageFilename: Bool = false,
        showsThumbnailStrip: Bool = false,
        onSelectionChange: ((Int) -> Void)? = nil
    ) {
        self.images = images
        self.hidesOrdinaryImageFilename = hidesOrdinaryImageFilename
        self.showsThumbnailStrip = showsThumbnailStrip
        self.onSelectionChange = onSelectionChange
        let clamped = images.isEmpty ? 0 : max(0, min(images.count - 1, initialIndex))
        _currentIndex = State(initialValue: clamped)
    }

    private var currentImage: DesktopMessageImage? {
        guard !images.isEmpty else { return nil }
        return images[max(0, min(images.count - 1, currentIndex))]
    }

    private var headerTitle: String {
        guard let currentImage else { return "原图" }
        if let visible = DesktopMessageImageDisplayPolicy.visibleCaption(
            for: currentImage,
            hidesOrdinaryImageFilename: hidesOrdinaryImageFilename
        ) {
            return visible
        }
        return hidesOrdinaryImageFilename ? "原图" : currentImage.displayTitle
    }

    var body: some View {
        VStack(spacing: 12) {
            HStack(spacing: 10) {
                Text(headerTitle)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(DesktopTheme.ink)
                    .lineLimit(1)

                if images.count > 1 {
                    Text("\(currentIndex + 1) / \(images.count)")
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundStyle(DesktopTheme.inkSecondary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(DesktopTheme.paperDeep, in: Capsule())
                        .accessibilityIdentifier("amber.imagePreview.counter")
                }

                Spacer()

                if let currentImage, let rawSource = currentImage.sourceURL, let url = URL(string: rawSource) {
                    Button("打开来源") {
                        openURL(url)
                    }
                }

                if let currentImage {
                    Button(copied ? "已复制" : "复制图片") {
                        let source = currentImage.url
                        Task {
                            let succeeded = await DesktopRemoteImageCache.shared.copyImageToPasteboard(from: source)
                            if self.currentImage?.url == source { copied = succeeded }
                        }
                    }
                }

                if images.count > 1 {
                    Button {
                        selectIndex(currentIndex - 1)
                    } label: {
                        Image(systemName: "chevron.left")
                    }
                    .keyboardShortcut(.leftArrow, modifiers: [])
                    .disabled(currentIndex == 0)
                    .help("上一张")
                    .accessibilityLabel("上一张")
                    .accessibilityIdentifier("amber.imagePreview.previous")

                    Button {
                        selectIndex(currentIndex + 1)
                    } label: {
                        Image(systemName: "chevron.right")
                    }
                    .keyboardShortcut(.rightArrow, modifiers: [])
                    .disabled(currentIndex >= images.count - 1)
                    .help("下一张")
                    .accessibilityLabel("下一张")
                    .accessibilityIdentifier("amber.imagePreview.next")
                }

                Button("关闭") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }

            if let currentImage {
                DesktopMessageImageContent(
                    source: currentImage.url,
                    maxWidth: 780,
                    maxHeight: (showsThumbnailStrip && images.count > 1) ? 470 : 540,
                    loadsOriginal: true
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Text("暂无图片")
                    .font(.system(size: 13))
                    .foregroundStyle(DesktopTheme.inkSecondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            if showsThumbnailStrip && images.count > 1 {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(Array(images.enumerated()), id: \.offset) { index, item in
                            Button {
                                selectIndex(index)
                            } label: {
                                DesktopMessageImagePreviewThumb(
                                    source: item.url,
                                    selected: index == currentIndex
                                )
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("切换到第 \(index + 1) 张图片")
                            .accessibilityIdentifier("amber.imagePreview.thumb.\(index)")
                        }
                    }
                    .padding(.horizontal, 2)
                    .padding(.vertical, 2)
                }
            }
        }
        .padding(18)
        .frame(minWidth: 560, minHeight: 420)
        .background(DesktopTheme.paper)
    }

    private func selectIndex(_ next: Int) {
        guard !images.isEmpty else { return }
        let clamped = max(0, min(images.count - 1, next))
        guard clamped != currentIndex else { return }
        currentIndex = clamped
        copied = false
        onSelectionChange?(clamped)
    }
}

private struct DesktopMessageImagePreviewThumb: View {
    let source: String
    let selected: Bool
    @Environment(\.displayScale) private var displayScale
    @State private var loadedImage: NSImage?
    @State private var loadFailed = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        ZStack {
            DesktopTheme.card
            if let loadedImage {
                Image(nsImage: loadedImage)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
                    .frame(width: 64, height: 44)
            } else if loadFailed {
                Image(systemName: "photo")
                    .font(.system(size: 13))
                    .foregroundStyle(DesktopTheme.inkTertiary)
            } else {
                ProgressView()
                    .controlSize(.mini)
            }
        }
        .frame(width: 64, height: 44)
        .clipShape(shape)
        .overlay(
            shape.strokeBorder(
                selected ? DesktopTheme.accent : DesktopTheme.hairlineStrong,
                lineWidth: selected ? 2 : 1
            )
        )
        .task(id: source) {
            loadedImage = nil
            loadFailed = false
            let next = await DesktopRemoteImageCache.shared.loadImage(
                from: source,
                request: .init(width: 64, height: 44, scale: displayScale, tile: true)
            )
            guard !Task.isCancelled else { return }
            loadedImage = next
            loadFailed = next == nil
        }
    }
}
