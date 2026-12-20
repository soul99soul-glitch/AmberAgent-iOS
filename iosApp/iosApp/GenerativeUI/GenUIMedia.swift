import Foundation
import ImageIO
import UniformTypeIdentifiers
@preconcurrency import Shared

/// A document gets only images that were actually attached to the source turn.
struct GenUIMedia: Equatable, Sendable {
    struct Asset: Equatable, Sendable {
        let url: URL
        let bytes: Data
        let mime: String
    }
    private var aliases: [String:String] = [:]
    private var assets: [String:Asset] = [:]

    static func attachments(_ messages: [UIMessage], source: GenUINativeSource) -> [String] {
        guard let index = messages.lastIndex(where: { $0.id.toHexDashString() == source.messageID }) else { return [] }
        let turn = messages[...index]
        guard let start = turn.lastIndex(where: { $0.role == .user }) else { return [] }
        return turn[start...].flatMap { message in
            message.parts.flatMap { part -> [String] in
                if let image = part as? UIMessagePart.Image { return [image.url] }
                guard let tool = part as? UIMessagePart.Tool else { return [] }
                return tool.output.compactMap { ($0 as? UIMessagePart.Image)?.url }
            }
        }
    }

    static func load(_ attachments: [String], conversation: String) -> Self {
        var media = Self()
        for (offset,raw) in attachments.enumerated() {
            guard let ref = URL(string: raw), ref.query == nil, ref.fragment == nil,
                  let scheme = ref.scheme?.lowercased(), !ref.lastPathComponent.contains("..") else { continue }
            switch scheme {
            case "amber-blob": guard ref.host?.lowercased() == conversation.lowercased() else { continue }
            case ChatGeneratedImageURL.scheme: break
            case "file":
                guard ref.host?.isEmpty != false, ref.path.contains("/image-generation/") else { continue }
            default: continue
            }
            guard let url = ChatGeneratedImageURL.resolvedImageURL(from: raw), url.isFileURL,
                  (try? url.resourceValues(forKeys: [.isRegularFileKey,.isSymbolicLinkKey])).map({
                      $0.isRegularFile == true && $0.isSymbolicLink != true
                  }) == true else { continue }
            if scheme != "amber-blob" {
                let directory = URL.documentsDirectory.appending(path: "image-generation").resolvingSymlinksInPath()
                guard url.resolvingSymlinksInPath().deletingLastPathComponent().path == directory.path else { continue }
            }
            guard let bytes = try? Data(contentsOf: url, options: .mappedIfSafe),
                  let source = CGImageSourceCreateWithData(bytes as CFData, nil),
                  let uti = CGImageSourceGetType(source), let mime = UTType(uti as String)?.preferredMIMEType,
                  ["image/png","image/jpeg","image/webp","image/gif"].contains(mime),
                  CGImageSourceGetCount(source) > 0 else { continue }
            let token = UUID().uuidString.lowercased()
            media.assets[token] = Asset(url: url, bytes: bytes, mime: mime)
            media.aliases[url.lastPathComponent] = token
            media.aliases["image\(offset+1)"] = token
        }
        return media
    }

    func image(_ reference: String) -> Asset? { assets[aliases[reference] ?? reference] }

    func resolve(_ request: URLRequest) -> Asset? {
        guard request.httpMethod == "GET", let url = request.url,
              url.absoluteString == "amber-full-html://live/media/" + url.lastPathComponent else { return nil }
        return assets[url.lastPathComponent]
    }

    func materialize(_ html: String) -> String {
        var result = html
        for (name,token) in aliases where name.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "._-".contains($0)) }) {
            for quote in ["\"", "'"] {
                result = result.replacingOccurrences(of: quote + "/media/" + name + quote,
                                                     with: quote + "/media/" + token + quote)
            }
        }
        return result
    }
}
