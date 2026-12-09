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
    private var inFlight: [String: (UUID, Task<Decoded?, Never>)] = [:]
    private var pendingCopy: UUID?

    private func cachedImage(for key: String) -> NSImage? {
        memoryCache.object(forKey: key as NSString)
    }

    func loadImage(from raw: String, request: Request? = nil) async -> NSImage? {
        let key = await Self.cacheKey(raw: raw, request: request)
        guard !Task.isCancelled else { return nil }
        if let cached = cachedImage(for: key) { return cached }
        if let (_, running) = inFlight[key] { return await running.value?.image }
        let token = UUID()
        let task = Task { await Self.decode(raw: raw, request: request) }
        inFlight[key] = (token, task)
        let result = await task.value
        if inFlight[key]?.0 == token {
            inFlight[key] = nil
            if let result, result.cost <= Self.byteLimit {
                memoryCache.setObject(result.image, forKey: key as NSString, cost: result.cost)
            }
        }
        return result?.image
    }

    func clear() {
        memoryCache.removeAllObjects()
        for (_, task) in inFlight.values { task.cancel() }
        inFlight.removeAll()
    }

    @concurrent nonisolated private static func cacheKey(raw: String, request: Request?) async -> String {
        let digest = SHA256.hash(data: Data(raw.utf8))
        return Data(digest).base64EncodedString() + (request.map { ":\($0.width):\($0.height):\($0.scale):\($0.tile)" } ?? ":original")
    }

    @concurrent nonisolated private static func decode(raw: String, request: Request?) async -> Decoded? {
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
        } else {
            let url: URL
            if let parsed = URL(string: text), parsed.isFileURL { url = parsed }
            else if text.hasPrefix("/") || text.hasPrefix("./") || text.hasPrefix("../") {
                url = URL(fileURLWithPath: text)
            } else { return nil }
            guard let local = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
            data = local
        }
        guard !Task.isCancelled, let original = NSImage(data: data), original.size.width > 0, original.size.height > 0 else { return nil }
        let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary)
        let frames = source.map(CGImageSourceGetCount) ?? 1
        if let request, let source, frames == 1,
           let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
           let width = props[kCGImagePropertyPixelWidth] as? Int, let height = props[kCGImagePropertyPixelHeight] as? Int,
           width > 0, height > 0 {
            let rotated = (5...8).contains(props[kCGImagePropertyOrientation] as? Int ?? 1)
            let pixels = rotated ? CGSize(width: height, height: width) : CGSize(width: width, height: height)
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
                return Decoded(image: NSImage(cgImage: thumbnail, size: original.size),
                    cost: decodedCost(width: thumbnail.width, height: thumbnail.height, frames: 1))
            }
        }
        let rep = original.representations.max { Double($0.pixelsWide) * Double($0.pixelsHigh) < Double($1.pixelsWide) * Double($1.pixelsHigh) }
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
                .frame(width: min(220, maxWidth), height: min(132, maxHeight))
                .background(DesktopTheme.card, in: shape)
                .overlay(shape.strokeBorder(DesktopTheme.hairlineStrong, lineWidth: 1))
            }
        }
        .task(id: ImageLoadKey(source: source, request: request)) {
            loadedImage = nil
            loadFailed = false
            let next = await DesktopRemoteImageCache.shared.loadImage(from: source, request: request)
            guard !Task.isCancelled else { return }
            loadedImage = next
            loadFailed = next == nil
        }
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
