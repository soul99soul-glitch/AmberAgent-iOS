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

    func knownSize(_ source: String) -> CGSize? { sizes.object(forKey: source as NSString)?.sizeValue }

    func rememberSize(_ size: CGSize, for source: String) {
        guard size.width > 0, size.height > 0, source.utf8.count < 4 * 1024 * 1024 else { return }
        sizes.setObject(NSValue(size: size), forKey: source as NSString, cost: source.utf8.count)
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
        if let source,
           let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
           let width = props[kCGImagePropertyPixelWidth] as? Int,
           let height = props[kCGImagePropertyPixelHeight] as? Int,
           width > 0, height > 0 {
            let rotated = (5...8).contains(props[kCGImagePropertyOrientation] as? Int ?? 1)
            originalPixelSize = rotated ? (height, width) : (width, height)
            if validateSearchQuality,
               !DesktopSearchImageQualityEvaluator.isAcceptableDimensions(
                   width: originalPixelSize!.width,
                   height: originalPixelSize!.height
               ) {
                return nil
            }
        }

        if let request, let source, frames == 1, let originalPixelSize {
            let pixels = CGSize(width: originalPixelSize.width, height: originalPixelSize.height)
            let rendered = request.tile ? CGSize(width: request.width, height: request.height)
                : DesktopMessageImageView.fittedSize(for: original.size, maxWidth: request.width, maxHeight: request.height)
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
                return Decoded(image: NSImage(cgImage: thumbnail, size: original.size),
                    cost: decodedCost(width: thumbnail.width, height: thumbnail.height, frames: 1))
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

    func copyImageToPasteboard(from raw: String) async -> Bool {
        let token = UUID()
        pendingCopy = token
        let pasteboard = NSPasteboard.general
        let previousChangeCount = pasteboard.changeCount
        guard let image = await loadImage(from: raw), pendingCopy == token, !Task.isCancelled,
              pasteboard.changeCount == previousChangeCount else { return false }
        pasteboard.clearContents()
        return pasteboard.writeObjects([image])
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

private struct DesktopMessageImagePreview: View {
    let images: [DesktopMessageImage]
    @State private var currentIndex: Int
    @State private var copied = false
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL

    init(images: [DesktopMessageImage], initialIndex: Int) {
        self.images = images
        _currentIndex = State(initialValue: max(0, min(images.count - 1, initialIndex)))
    }

    private var currentImage: DesktopMessageImage {
        images[max(0, min(images.count - 1, currentIndex))]
    }

    var body: some View {
        VStack(spacing: 12) {
            HStack(spacing: 10) {
                Text(currentImage.displayTitle)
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
                }

                Spacer()

                if let rawSource = currentImage.sourceURL, let url = URL(string: rawSource) {
                    Button("打开来源") {
                        openURL(url)
                    }
                }

                Button(copied ? "已复制" : "复制图片") {
                    let source = currentImage.url
                    Task {
                        let succeeded = await DesktopRemoteImageCache.shared.copyImageToPasteboard(from: source)
                        if currentImage.url == source { copied = succeeded }
                    }
                }

                if images.count > 1 {
                    Button {
                        currentIndex = max(0, currentIndex - 1)
                        copied = false
                    } label: {
                        Image(systemName: "chevron.left")
                    }
                    .disabled(currentIndex == 0)

                    Button {
                        currentIndex = min(images.count - 1, currentIndex + 1)
                        copied = false
                    } label: {
                        Image(systemName: "chevron.right")
                    }
                    .disabled(currentIndex >= images.count - 1)
                }

                Button("关闭") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }

            DesktopMessageImageContent(
                source: currentImage.url,
                maxWidth: 780,
                maxHeight: 540,
                loadsOriginal: true
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .padding(18)
        .frame(minWidth: 560, minHeight: 420)
        .background(DesktopTheme.paper)
    }
}
