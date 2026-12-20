import ImageIO
import OSLog
import SwiftUI

/// An immutable document capability. No model string ever becomes a filesystem path.
struct GenUIMedia: Sendable {
    struct Asset: Sendable {
        let data: Data
        let mime: String
    }

    private(set) var assets = [String: Asset]()
    private(set) var tokens = [String: String]()

    init(images: [DesktopMessageImage] = [], html: String = "") {
        for (offset, image) in images.enumerated() {
            let key = "image\(offset + 1)"
            guard html.contains("mediaRef:" + key), let asset = Self.load(image) else { continue }
            let token = UUID().uuidString.lowercased()
            assets[token] = asset
            tokens[key] = token
        }
    }

    static func load(_ image: DesktopMessageImage) -> Asset? {
        let raw = image.url
        let data: Data
        if raw.hasPrefix("data:image/"), let comma = raw.firstIndex(of: ","),
           raw[..<comma].hasSuffix(";base64"), raw.utf8.count <= 45_000_000,
           let decoded = Data(base64Encoded: String(raw[raw.index(after: comma)...])) {
            data = decoded
        } else {
            guard let url = URL(string: raw), url.isFileURL, url.host == nil || url.host == "",
                  url.query == nil, url.fragment == nil else { return nil }
            let root = DesktopDocumentImport.attachmentDirectory.resolvingSymlinksInPath()
            let file = url.standardizedFileURL.resolvingSymlinksInPath()
            guard file.path.hasPrefix(root.path + "/"),
                  let info = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  info.isRegularFile == true, let size = info.fileSize, size <= DesktopDocumentImport.maximumFileBytes,
                  let bytes = try? Data(contentsOf: file) else { return nil }
            data = bytes
        }
        guard data.count <= DesktopDocumentImport.maximumFileBytes,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let type = CGImageSourceGetType(source) as String?,
              let mime = ["public.png":"image/png","public.jpeg":"image/jpeg",
                          "org.webmproject.webp":"image/webp","com.compuserve.gif":"image/gif"][type],
              CGImageSourceGetCount(source) > 0 else { return nil }
        return Asset(data: data, mime: mime)
    }

    func resolve(_ html: String) -> String {
        tokens.reduce(html) { text, entry in
            text.replacingOccurrences(of: "mediaRef:\(entry.key)(?![A-Za-z0-9_-])",
                with: "amber-full-html://live/media/" + entry.value, options: .regularExpression)
        }
    }
}

struct GenUIMediaImage: View {
    let node: GenUIObject
    let reference: String?
    let images: [DesktopMessageImage]
    @State private var image: NSImage?

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            if let image {
                Image(nsImage: image).resizable().scaledToFit()
                    .aspectRatio(node["aspectRatio"]?.doubleValue.map { CGFloat($0) }, contentMode: .fit)
                    .frame(maxHeight: 340).clipShape(RoundedRectangle(cornerRadius: 10))
            }
            if let caption = node["caption"]?.stringValue { Text(caption).font(.caption).foregroundStyle(.secondary) }
        }
        .task(id: reference) {
            image = nil
            guard let reference, let index = images.indices.first(where: { "image\($0 + 1)" == reference }) else {
                GenUICompiler.log.debug("missing_media")
                return
            }
            let input = images[index]
            let data = await Task.detached { GenUIMedia.load(input)?.data }.value
            guard !Task.isCancelled else { return }
            if let data { image = NSImage(data: data) }
            if image == nil { GenUICompiler.log.debug("missing_media") }
        }
    }
}
