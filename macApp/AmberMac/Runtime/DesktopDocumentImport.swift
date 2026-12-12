import AppKit
import AVFoundation
import Foundation
import ImageIO
import PDFKit
import UniformTypeIdentifiers
import zlib

struct DesktopImportedDocument: Identifiable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable { case text, pdf, document, presentation, image, video, audio, file }
    struct Image: Equatable, Sendable {
        let dataURL: String
        let thumbnailData: Data
        let pixelWidth: Int
        let pixelHeight: Int
        let mimeType: String
    }
    let id: UUID
    let name: String
    let sourceURL: URL?
    let kind: Kind
    let byteCount: Int
    let text: String
    let image: Image?
    let pageCount: Int?
    let note: String?
    let mimeType: String
    let preservedFileURL: URL?
    let durationSeconds: Double?
    let thumbnailURL: URL?
    let mediaThumbnailData: Data?

    init(
        id: UUID,
        name: String,
        sourceURL: URL?,
        kind: Kind,
        byteCount: Int,
        text: String,
        image: Image?,
        pageCount: Int?,
        note: String?,
        mimeType: String? = nil,
        preservedFileURL: URL? = nil,
        durationSeconds: Double? = nil,
        thumbnailURL: URL? = nil,
        mediaThumbnailData: Data? = nil
    ) {
        self.id = id
        self.name = name
        self.sourceURL = sourceURL
        self.kind = kind
        self.byteCount = byteCount
        self.text = text
        self.image = image
        self.pageCount = pageCount
        self.note = note
        if let mimeType, !mimeType.isEmpty {
            self.mimeType = mimeType
        } else if let imageMime = image?.mimeType, !imageMime.isEmpty {
            self.mimeType = imageMime
        } else {
            self.mimeType = DesktopDocumentImport.resolveMimeType(name: name, kind: kind)
        }
        self.preservedFileURL = preservedFileURL ?? sourceURL
        self.durationSeconds = durationSeconds
        self.thumbnailURL = thumbnailURL
        self.mediaThumbnailData = mediaThumbnailData
    }
}

enum DesktopDocumentImport {
    static let maximumFileBytes = 32 * 1_024 * 1_024
    static let maximumInlineMediaBytes = 15 * 1_024 * 1_024

    static func read(_ url: URL) async throws -> DesktopImportedDocument {
        if let media = detectMediaKind(name: url.lastPathComponent, remoteType: nil) {
            return try await readMediaFile(url, kind: media.kind, mimeType: media.mimeType)
        }
        let task = Task.detached(priority: .userInitiated) { try readSynchronously(url) }
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }

    static func readImageData(_ data: Data, name: String) async throws -> DesktopImportedDocument {
        let task = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            guard data.count <= maximumFileBytes else { throw failure("图片超过 32 MB 导入上限。") }
            let result = try readImage(data)
            let image = result.image
            let suffix = ["image/png": "png", "image/jpeg": "jpg", "image/gif": "gif", "image/webp": "webp"][image.mimeType] ?? "png"
            let base = ((name as NSString).lastPathComponent as NSString).deletingPathExtension
            let filename = (base.isEmpty ? "粘贴图片" : base) + "." + suffix
            try Task.checkCancellation()
            return DesktopImportedDocument(id: UUID(), name: filename, sourceURL: nil, kind: .image,
                byteCount: result.byteCount, text: "", image: image, pageCount: nil, note: nil)
        }
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }

    static func readAttachment(_ data: Data, name: String, mimeType: String) async throws -> DesktopImportedDocument {
        if let media = detectMediaKind(name: name, remoteType: UTType(mimeType: mimeType), explicitMime: mimeType) {
            return try await readMediaData(data, name: name, kind: media.kind, mimeType: media.mimeType)
        }
        let task = Task.detached(priority: .userInitiated) {
            try readContents(data, name: name, sourceURL: nil, remoteType: UTType(mimeType: mimeType))
        }
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }

    static func detectMediaKind(
        name: String,
        remoteType: UTType?,
        explicitMime: String? = nil
    ) -> (kind: DesktopImportedDocument.Kind, mimeType: String)? {
        if let explicit = explicitMime?.split(separator: ";").first.map(String.init)?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            if explicit.hasPrefix("video/") { return (.video, explicit) }
            if explicit.hasPrefix("audio/") { return (.audio, explicit) }
        }
        let ext = (name as NSString).pathExtension.lowercased()
        switch ext {
        case "mp4", "m4v": return (.video, "video/mp4")
        case "mov": return (.video, "video/quicktime")
        case "webm": return (.video, "video/webm")
        case "mpeg", "mpg": return (.video, "video/mpeg")
        case "3gp", "3gpp": return (.video, "video/3gpp")
        case "mp3": return (.audio, "audio/mpeg")
        case "wav", "wave": return (.audio, "audio/wav")
        case "m4a": return (.audio, "audio/mp4")
        case "aac": return (.audio, "audio/aac")
        case "ogg", "oga", "opus": return (.audio, "audio/ogg")
        case "flac": return (.audio, "audio/flac")
        case "weba": return (.audio, "audio/webm")
        default: break
        }
        let inferred = UTType(filenameExtension: ext) ?? remoteType
        if let inferred {
            if inferred.conforms(to: .movie) || inferred.conforms(to: .video) {
                return (.video, inferred.preferredMIMEType ?? "video/mp4")
            }
            if inferred.conforms(to: .audio) {
                return (.audio, inferred.preferredMIMEType ?? "audio/mpeg")
            }
        }
        return nil
    }

    private static func readMediaFile(
        _ url: URL,
        kind: DesktopImportedDocument.Kind,
        mimeType: String
    ) async throws -> DesktopImportedDocument {
        let copied = try await Task.detached(priority: .userInitiated) { () throws -> (url: URL, size: Int) in
            try Task.checkCancellation()
            let granted = url.startAccessingSecurityScopedResource()
            defer { if granted { url.stopAccessingSecurityScopedResource() } }
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard values.isRegularFile == true else { throw failure("请选择普通文件。") }
            if let size = values.fileSize, size > maximumInlineMediaBytes {
                let mb = String(format: "%.1f", Double(size) / (1024.0 * 1024.0))
                throw failure("附件大小超过 15 MB 上限（当前 \(mb) MB），请压缩后再发送。")
            }
            guard let target = copyOriginalFile(from: url, name: url.lastPathComponent) else {
                throw failure("无法保存所选媒体文件。")
            }
            let attrs = try FileManager.default.attributesOfItem(atPath: target.path)
            let finalSize = (attrs[.size] as? NSNumber)?.intValue ?? (values.fileSize ?? 0)
            if finalSize > maximumInlineMediaBytes {
                try? FileManager.default.removeItem(at: target)
                let mb = String(format: "%.1f", Double(finalSize) / (1024.0 * 1024.0))
                throw failure("附件大小超过 15 MB 上限（当前 \(mb) MB），请压缩后再发送。")
            }
            guard finalSize > 0 else {
                try? FileManager.default.removeItem(at: target)
                throw failure("媒体文件内容为空。")
            }
            return (target, finalSize)
        }.value
        return await buildImportedMediaDocument(
            name: url.lastPathComponent,
            sourceURL: url,
            preservedURL: copied.url,
            kind: kind,
            mimeType: mimeType,
            byteCount: copied.size
        )
    }

    private static func readMediaData(
        _ data: Data,
        name: String,
        kind: DesktopImportedDocument.Kind,
        mimeType: String
    ) async throws -> DesktopImportedDocument {
        guard data.count <= maximumInlineMediaBytes else {
            let mb = String(format: "%.1f", Double(data.count) / (1024.0 * 1024.0))
            throw failure("附件大小超过 15 MB 上限（当前 \(mb) MB），请压缩后再发送。")
        }
        guard !data.isEmpty else { throw failure("媒体文件内容为空。") }
        guard let preserved = persistOriginalFile(data: data, name: name) else {
            throw failure("无法保存媒体附件。")
        }
        return await buildImportedMediaDocument(
            name: name,
            sourceURL: nil,
            preservedURL: preserved,
            kind: kind,
            mimeType: mimeType,
            byteCount: data.count
        )
    }

    private static func buildImportedMediaDocument(
        name: String,
        sourceURL: URL?,
        preservedURL: URL,
        kind: DesktopImportedDocument.Kind,
        mimeType: String,
        byteCount: Int
    ) async -> DesktopImportedDocument {
        let asset = AVURLAsset(url: preservedURL)
        var durationSeconds: Double?
        if let duration = try? await asset.load(.duration) {
            let secs = CMTimeGetSeconds(duration)
            if secs.isFinite && secs > 0 { durationSeconds = secs }
        }
        var thumbURL: URL?
        var thumbData: Data?
        if kind == .video {
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 480, height: 480)
            if let cgImage = try? await withCheckedThrowingContinuation({ (cont: CheckedContinuation<CGImage, Error>) in
                generator.generateCGImageAsynchronously(for: .zero) { image, _, error in
                    if let image { cont.resume(returning: image) }
                    else { cont.resume(throwing: error ?? URLError(.cannotDecodeContentData)) }
                }
            }) {
                let rep = NSBitmapImageRep(cgImage: cgImage)
                if let jpeg = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.72]) {
                    let target = preservedURL.deletingPathExtension().appendingPathExtension("thumb.jpg")
                    try? jpeg.write(to: target, options: .atomic)
                    thumbURL = target
                    thumbData = jpeg
                }
            }
        }
        return DesktopImportedDocument(
            id: UUID(),
            name: name,
            sourceURL: sourceURL,
            kind: kind,
            byteCount: byteCount,
            text: "",
            image: nil,
            pageCount: nil,
            note: nil,
            mimeType: mimeType,
            preservedFileURL: preservedURL,
            durationSeconds: durationSeconds,
            thumbnailURL: thumbURL,
            mediaThumbnailData: thumbData
        )
    }

    private static func copyOriginalFile(from source: URL, name: String) -> URL? {
        let sanitized = name
            .split(whereSeparator: { $0 == "/" || $0 == "\\" })
            .last
            .map(String.init)
            .flatMap { $0 == "." || $0 == ".." || $0.isEmpty ? nil : $0 } ?? "attachment"
        let baseDir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = baseDir
            .appendingPathComponent("AmberMacAttachments", isDirectory: true)
            .appendingPathComponent(UUID().uuidString.lowercased(), isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let target = dir.appendingPathComponent(sanitized)
            try FileManager.default.copyItem(at: source, to: target)
            return target
        } catch {
            return nil
        }
    }

    private static func readSynchronously(_ url: URL) throws -> DesktopImportedDocument {
        try Task.checkCancellation()
        let granted = url.startAccessingSecurityScopedResource()
        defer { if granted { url.stopAccessingSecurityScopedResource() } }
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values.isRegularFile == true else { throw failure("请选择普通文件。") }
        if let size = values.fileSize {
            guard size <= maximumFileBytes else { throw failure("文件超过 32 MB 导入上限。") }
        }
        let data = try Data(contentsOf: url)
        guard data.count <= maximumFileBytes else { throw failure("文件超过 32 MB 导入上限。") }
        return try readContents(data, name: url.lastPathComponent, sourceURL: url)
    }

    private static func readContents(_ data: Data, name: String, sourceURL: URL?, remoteType: UTType? = nil) throws -> DesktopImportedDocument {
        try Task.checkCancellation()
        let remote = sourceURL == nil
        let maxRemoteText = 24_000
        let nameExtension = (name as NSString).pathExtension.lowercased()
        let ext = nameExtension.isEmpty ? (remoteType?.preferredFilenameExtension ?? "") : nameExtension
        let type = UTType(filenameExtension: ext)
        var kind: DesktopImportedDocument.Kind = .text
        var text = ""
        var image: DesktopImportedDocument.Image?
        var pages: Int?
        var note: String?
        let preservedURL = persistOriginalFile(data: data, name: name)
        let resolvedMime = resolveMimeType(name: name, remoteType: remoteType)
        if ["png", "jpg", "jpeg", "gif", "webp", "heic", "heif", "tif", "tiff", "bmp"].contains(ext) ||
            type?.conforms(to: .image) == true || remoteType?.conforms(to: .image) == true {
            kind = .image
            image = try readImage(data, remote: remote).image
        } else if ext == "pdf" {
            kind = .pdf
            if let pdf = PDFDocument(data: data), !pdf.isLocked {
                pages = pdf.pageCount
                var sections: [String] = []
                var emptyPages = 0
                var extracted = 0
                for index in 0..<(remote ? min(pdf.pageCount, 128) : pdf.pageCount) {
                    try Task.checkCancellation()
                    let pageText = pdf.page(at: index)?.string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    if pageText.isEmpty { emptyPages += 1 }
                    else {
                        let content = remote ? String(pageText.unicodeScalars.prefix(maxRemoteText - extracted)) : pageText
                        sections.append("[第 \(index + 1) 页]\n\(content)")
                        if remote {
                            extracted += content.unicodeScalars.count
                            if extracted >= maxRemoteText { break }
                        }
                    }
                }
                text = sections.joined(separator: "\n\n")
                if sections.isEmpty {
                    note = "已保留原 PDF 文件"
                } else if emptyPages > 0 {
                    note = "已保留原 PDF 文件（\(emptyPages) 页无可选文字）"
                }
            } else {
                note = "已保留原 PDF 文件"
            }
        } else if ext == "pptx" {
            kind = .presentation
            let result = try readPresentation(data, maxText: remote ? maxRemoteText : nil)
            text = result.text
            pages = result.pages
            if result.emptyPages > 0 { note = "已保留原演示文稿（\(result.emptyPages) 张幻灯片无可选文字）" }
        } else if remote && ext == "docx" {
            kind = .document
            if let archive = try? DesktopOfficeArchive(data),
               let content = try? archive.entry("word/document.xml", maximumBytes: 2 * 1024 * 1024) {
                let document = DesktopOfficeXML(mode: .text)
                if (try? document.parse(content)) != nil {
                    text = document.text
                }
            }
            if text.isEmpty { note = "已保留原 Word 文件" }
        } else if ["doc", "docx", "rtf"].contains(ext) {
            kind = .document
            let documentType: NSAttributedString.DocumentType = ext == "docx" ? .officeOpenXML : ext == "doc" ? .docFormat : .rtf
            text = (try? NSAttributedString(data: data, options: [.documentType: documentType], documentAttributes: nil).string) ?? ""
            if text.isEmpty { note = "已保留原文档文件" }
        } else if ["html", "htm"].contains(ext) {
            kind = .document
            if let decoded = decodeText(data),
               let html = try? XMLDocument(xmlString: decoded, options: [.documentTidyHTML, .nodeLoadExternalEntitiesNever]) {
                text = html.rootElement().map(htmlText) ?? ""
            }
        } else if type?.conforms(to: .text) == true || ["txt", "text", "md", "markdown", "json", "jsonl", "csv", "log", "yaml", "yml", "toml", "swift", "kt", "py", "js", "ts", "tsx", "jsx", "sh", "sql", "xml"].contains(ext) {
            kind = .text
            if let decoded = decodeText(data),
               !decoded.unicodeScalars.contains(where: {
                   remote ? CharacterSet.controlCharacters.contains($0) && !"\r\n\t".unicodeScalars.contains($0) : $0.value == 0
               }) {
                text = decoded
            } else {
                kind = .file
                note = "已保留原文件"
            }
        } else {
            kind = .file
            note = "已保留原文件"
        }
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if remote, text.unicodeScalars.count > maxRemoteText {
            text = String(text.unicodeScalars.prefix(maxRemoteText)) + "\n[附件内容已截断]"
        }
        try Task.checkCancellation()
        return DesktopImportedDocument(
            id: UUID(),
            name: name,
            sourceURL: sourceURL,
            kind: kind,
            byteCount: data.count,
            text: text,
            image: image,
            pageCount: pages,
            note: note,
            mimeType: image?.mimeType ?? resolvedMime,
            preservedFileURL: preservedURL ?? sourceURL
        )
    }

    static func resolveMimeType(name: String, kind: DesktopImportedDocument.Kind? = nil, remoteType: UTType? = nil) -> String {
        let ext = (name as NSString).pathExtension.lowercased()
        switch ext {
        case "pdf": return "application/pdf"
        case "docx": return "application/vnd.openxmlformats-officedocument.wordprocessingml.document"
        case "doc": return "application/msword"
        case "pptx": return "application/vnd.openxmlformats-officedocument.presentationml.presentation"
        case "xlsx": return "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "webp": return "image/webp"
        case "gif": return "image/gif"
        case "mp4", "m4v": return "video/mp4"
        case "mov": return "video/quicktime"
        case "webm": return "video/webm"
        case "mpeg", "mpg": return "video/mpeg"
        case "3gp", "3gpp": return "video/3gpp"
        case "mp3": return "audio/mpeg"
        case "wav", "wave": return "audio/wav"
        case "m4a": return "audio/mp4"
        case "aac": return "audio/aac"
        case "ogg", "oga", "opus": return "audio/ogg"
        case "flac": return "audio/flac"
        case "weba": return "audio/webm"
        case "txt", "md", "markdown": return "text/plain"
        case "json": return "application/json"
        case "csv": return "text/csv"
        default: break
        }
        if let preferred = UTType(filenameExtension: ext)?.preferredMIMEType, !preferred.isEmpty {
            return preferred
        }
        if let preferred = remoteType?.preferredMIMEType, !preferred.isEmpty {
            return preferred
        }
        if kind == .text { return "text/plain" }
        return "application/octet-stream"
    }

    private static func persistOriginalFile(data: Data, name: String) -> URL? {
        let sanitized = name
            .split(whereSeparator: { $0 == "/" || $0 == "\\" })
            .last
            .map(String.init)
            .flatMap { $0 == "." || $0 == ".." || $0.isEmpty ? nil : $0 } ?? "attachment"
        let baseDir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = baseDir
            .appendingPathComponent("AmberMacAttachments", isDirectory: true)
            .appendingPathComponent(UUID().uuidString.lowercased(), isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let target = dir.appendingPathComponent(sanitized)
            try data.write(to: target, options: .atomic)
            return target
        } catch {
            return nil
        }
    }

    private static func decodeText(_ data: Data) -> String? {
        if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]) { return String(data: data, encoding: .utf16) }
        if data.starts(with: [0xEF, 0xBB, 0xBF]) { return String(data: data.dropFirst(3), encoding: .utf8) }
        if let text = String(data: data, encoding: .utf8) { return text }
        let encoding = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
        return String(data: data, encoding: encoding)
    }

    private static func htmlText(_ node: XMLNode) -> String {
        if node.kind == .text { return node.stringValue ?? "" }
        let name = node.name?.lowercased() ?? ""
        if ["head", "script", "style"].contains(name) { return "" }
        let text = (node.children ?? []).map(htmlText).joined()
        return text + (["p", "div", "li", "br", "h1", "h2", "h3", "tr", "section"].contains(name) ? "\n" : "")
    }

    private static func readImage(_ data: Data, remote: Bool = false) throws -> (image: DesktopImportedDocument.Image, byteCount: Int) {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let identifier = CGImageSourceGetType(source),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int, width > 0, height > 0,
              !remote || width <= 40_000_000 / height,
              let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: 256,
                kCGImageSourceCreateThumbnailWithTransform: true,
              ] as CFDictionary) else { throw failure("图片无法解码，请选择有效的图片文件。") }
        let thumbnailData = try png(thumbnail)
        let mime: String
        let original: Data
        let supportedMimes = ["public.png": "image/png", "public.jpeg": "image/jpeg", "com.compuserve.gif": "image/gif", "org.webmproject.webp": "image/webp"]
        var outputWidth = width
        var outputHeight = height
        if let supportedMime = supportedMimes[identifier as String] {
            mime = supportedMime
            original = data
        } else {
            guard let decoded = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: remote ? min(2048, max(width, height)) : max(width, height),
                kCGImageSourceCreateThumbnailWithTransform: true,
            ] as CFDictionary) else {
                throw failure("此图片格式无法转换为模型可用的 PNG。")
            }
            mime = "image/png"
            original = try png(decoded)
            outputWidth = decoded.width
            outputHeight = decoded.height
        }
        return (.init(dataURL: "data:\(mime);base64,\(original.base64EncodedString())", thumbnailData: thumbnailData,
            pixelWidth: outputWidth, pixelHeight: outputHeight, mimeType: mime), original.count)
    }

    private static func png(_ image: CGImage) throws -> Data {
        let result = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(result, UTType.png.identifier as CFString, 1, nil) else {
            throw failure("无法创建图片预览。")
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw failure("图片转换失败。") }
        return result as Data
    }

    private static func readPresentation(_ data: Data, maxText: Int? = nil) throws -> (text: String, pages: Int, emptyPages: Int) {
        let archive = try DesktopOfficeArchive(data)
        let maximumBytes = maxText == nil ? DesktopOfficeArchive.maximumEntryBytes : 2 * 1024 * 1024
        guard let presentation = try archive.entry("ppt/presentation.xml", maximumBytes: maximumBytes),
              let relationships = try archive.entry("ppt/_rels/presentation.xml.rels", maximumBytes: maximumBytes) else {
            throw failure("PPTX 缺少演示文稿目录，无法确认幻灯片顺序。")
        }
        let ids = DesktopOfficeXML(mode: .presentation)
        try ids.parse(presentation)
        let targets = DesktopOfficeXML(mode: .relationships)
        try targets.parse(relationships)
        guard !ids.ids.isEmpty else { throw failure("PPTX 中没有幻灯片。") }
        var sections: [String] = []
        var empty = 0
        var extracted = 0
        for (index, id) in ids.ids.prefix(maxText == nil ? ids.ids.count : 128).enumerated() {
            try Task.checkCancellation()
            guard let target = targets.targets[id] else { throw failure("PPTX 幻灯片引用不完整。") }
            let name = target.hasPrefix("/") ? String(target.dropFirst()) : ("ppt/" + target as NSString).standardizingPath
            guard name.hasPrefix("ppt/"), let slide = try archive.entry(name, maximumBytes: maximumBytes) else { throw failure("PPTX 中的幻灯片文件缺失。") }
            let content = DesktopOfficeXML(mode: .text)
            try content.parse(slide)
            let text = content.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if text.isEmpty { empty += 1 }
            else {
                let content = maxText.map { String(text.unicodeScalars.prefix($0 - extracted)) } ?? text
                sections.append("[第 \(index + 1) 张幻灯片]\n\(content)")
                if let maxText {
                    extracted += content.unicodeScalars.count
                    if extracted >= maxText { break }
                }
            }
        }
        guard !sections.isEmpty else { throw failure("PPTX 没有可提取文字；图片中的内容不会被自动识别。") }
        return (sections.joined(separator: "\n\n"), ids.ids.count, empty)
    }

    fileprivate static func failure(_ message: String) -> DesktopRuntimeError { .message(message) }
}

/// Extracts file URLs or raw image payloads from `NSPasteboard` for ⌘V in the composer.
/// File URLs always win over image types because Finder writes a file icon TIFF alongside `.fileURL`.
enum DesktopPasteboardImport {
    static func isPasteShortcut(modifierFlags: NSEvent.ModifierFlags, charactersIgnoringModifiers: String?, keyCode: UInt16) -> Bool {
        let modifiers = modifierFlags.intersection([.command, .control, .option, .shift])
        guard modifiers == [.command] else { return false }
        if let chars = charactersIgnoringModifiers?.lowercased(), !chars.isEmpty {
            return chars == "v"
        }
        return keyCode == 9
    }

    static func fileURLs(from pasteboard: NSPasteboard) -> [URL] {
        var urls: [URL] = []
        if let objects = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [NSURL] {
            urls.append(contentsOf: objects.map { $0 as URL }.filter(\.isFileURL))
        }
        if urls.isEmpty {
            for item in pasteboard.pasteboardItems ?? [] {
                if let data = item.data(forType: .fileURL),
                   let url = URL(dataRepresentation: data, relativeTo: nil, isAbsolute: true),
                   url.isFileURL {
                    urls.append(url)
                } else if let string = item.string(forType: .fileURL),
                          let url = URL(string: string),
                          url.isFileURL {
                    urls.append(url)
                }
            }
        }
        var seen = Set<URL>()
        return urls.filter { seen.insert($0.standardizedFileURL).inserted }
    }

    static func imagePayload(from pasteboard: NSPasteboard) -> (data: Data, name: String)? {
        let preferredTypes: [(NSPasteboard.PasteboardType, String)] = [
            (.png, "剪贴板图片.png"),
            (NSPasteboard.PasteboardType(UTType.jpeg.identifier), "剪贴板图片.jpg"),
            (NSPasteboard.PasteboardType(UTType.gif.identifier), "剪贴板图片.gif"),
            (NSPasteboard.PasteboardType(UTType.webP.identifier), "剪贴板图片.webp"),
            (.tiff, "剪贴板图片.tiff"),
        ]
        for (type, name) in preferredTypes {
            if let data = pasteboard.data(forType: type), !data.isEmpty {
                return (data, name)
            }
            if let data = pasteboard.pasteboardItems?.lazy.compactMap({ $0.data(forType: type) }).first(where: { !$0.isEmpty }) {
                return (data, name)
            }
        }
        let allTypes = (pasteboard.types ?? []) + (pasteboard.pasteboardItems?.flatMap(\.types) ?? [])
        for type in allTypes {
            guard let imageType = UTType(type.rawValue), imageType.conforms(to: .image) else { continue }
            let data = pasteboard.data(forType: type)
                ?? pasteboard.pasteboardItems?.lazy.compactMap({ $0.data(forType: type) }).first
            if let data, !data.isEmpty {
                return (data, "剪贴板图片." + (imageType.preferredFilenameExtension ?? "png"))
            }
        }
        return nil
    }
}

private final class DesktopOfficeXML: NSObject, XMLParserDelegate {
    enum Mode { case presentation, relationships, text }
    let mode: Mode
    var ids: [String] = []
    var targets: [String: String] = [:]
    var text = ""
    private var readingText = false
    init(mode: Mode) { self.mode = mode }
    func parse(_ data: Data) throws {
        let parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false
        parser.delegate = self
        guard parser.parse() else { throw DesktopDocumentImport.failure("Office 文档中的 XML 已损坏。") }
    }
    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes: [String: String]) {
        let name = elementName.split(separator: ":").last.map(String.init) ?? elementName
        switch mode {
        case .presentation:
            if name == "sldId", let id = attributes.first(where: { $0.key.hasSuffix(":id") })?.value { ids.append(id) }
        case .relationships:
            if name == "Relationship", attributes["TargetMode"] != "External", let id = attributes["Id"], let target = attributes["Target"] { targets[id] = target }
        case .text:
            if name == "t" { readingText = true }
            if name == "br" { text += "\n" }
        }
    }
    func parser(_ parser: XMLParser, foundCharacters string: String) { if readingText { text += string } }
    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        let name = elementName.split(separator: ":").last.map(String.init) ?? elementName
        if name == "t" { readingText = false }
        if mode == .text, name == "p" { text += "\n" }
    }
}

// Adapted from this repository's IOSDocumentZipReader. No paths are extracted to disk.
private struct DesktopOfficeArchive {
    static let maximumEntryBytes = 64 * 1024 * 1024
    struct Entry { let method: UInt16; let offset: Int; let compressed: Int; let expanded: Int; let crc: UInt32 }
    let data: Data
    var entries: [String: Entry] = [:]
    init(_ data: Data) throws {
        self.data = data
        guard let end = data.range(of: Data([0x50, 0x4b, 0x05, 0x06]), options: .backwards,
            in: max(0, data.count - 65_557)..<data.count)?.lowerBound,
            try data.officeUInt16(end + 4) == 0, try data.officeUInt16(end + 6) == 0,
            end + 22 + Int(try data.officeUInt16(end + 20)) == data.count else { throw Self.badArchive() }
        let count = Int(try data.officeUInt16(end + 10))
        var cursor = Int(try data.officeUInt32(end + 16))
        guard count < 65_535, cursor < end else { throw Self.badArchive() }
        for _ in 0..<count {
            guard try data.officeUInt32(cursor) == 0x02014b50,
                  try data.officeUInt16(cursor + 8) & 1 == 0 else { throw Self.badArchive() }
            let nameLength = Int(try data.officeUInt16(cursor + 28))
            let extraLength = Int(try data.officeUInt16(cursor + 30))
            let commentLength = Int(try data.officeUInt16(cursor + 32))
            let nameStart = cursor + 46
            let next = nameStart + nameLength + extraLength + commentLength
            guard next <= end, let name = String(data: data[nameStart..<(nameStart + nameLength)], encoding: .utf8) else { throw Self.badArchive() }
            let expanded = Int(try data.officeUInt32(cursor + 24))
            guard expanded <= Self.maximumEntryBytes else { throw DesktopDocumentImport.failure("Office 文档单个文本条目超过 64 MB，无法导入。") }
            entries[name] = Entry(method: try data.officeUInt16(cursor + 10), offset: Int(try data.officeUInt32(cursor + 42)),
                compressed: Int(try data.officeUInt32(cursor + 20)), expanded: expanded, crc: try data.officeUInt32(cursor + 16))
            cursor = next
        }
    }
    func entry(_ name: String, maximumBytes: Int = Self.maximumEntryBytes) throws -> Data? {
        guard let entry = entries[name] else { return nil }
        guard entry.expanded <= maximumBytes else { throw DesktopDocumentImport.failure("Office 文档文本条目超过导入上限。") }
        guard try data.officeUInt32(entry.offset) == 0x04034b50 else { throw Self.badArchive() }
        let start = entry.offset + 30 + Int(try data.officeUInt16(entry.offset + 26)) + Int(try data.officeUInt16(entry.offset + 28))
        let end = start + entry.compressed
        guard start >= 0, end <= data.count else { throw Self.badArchive() }
        let compressed = Data(data[start..<end])
        let result: Data
        switch entry.method {
        case 0: result = compressed
        case 8:
            var stream = z_stream()
            guard inflateInit2_(&stream, -MAX_WBITS, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else { throw Self.badArchive() }
            defer { inflateEnd(&stream) }
            var output = Data(count: max(entry.expanded, 1))
            let status = output.withUnsafeMutableBytes { destination in
                compressed.withUnsafeBytes { source in
                    stream.next_in = UnsafeMutablePointer(mutating: source.bindMemory(to: Bytef.self).baseAddress)
                    stream.avail_in = uInt(compressed.count)
                    stream.next_out = destination.bindMemory(to: Bytef.self).baseAddress
                    stream.avail_out = uInt(destination.count)
                    return inflate(&stream, Z_FINISH)
                }
            }
            guard status == Z_STREAM_END, stream.total_out == entry.expanded else { throw Self.badArchive() }
            result = Data(output.prefix(entry.expanded))
        default: throw DesktopDocumentImport.failure("Office 文档使用了暂不支持的 ZIP 压缩方式。")
        }
        let checksum = result.withUnsafeBytes { crc32(0, $0.bindMemory(to: Bytef.self).baseAddress, uInt(result.count)) }
        guard result.count == entry.expanded, UInt32(truncatingIfNeeded: checksum) == entry.crc else { throw Self.badArchive() }
        return result
    }
    private static func badArchive() -> DesktopRuntimeError { DesktopDocumentImport.failure("Office 文档 ZIP 已损坏、加密或使用了不支持的格式。") }
}

private extension Data {
    func officeUInt16(_ offset: Int) throws -> UInt16 {
        guard offset >= 0, offset <= count - 2 else { throw DesktopDocumentImport.failure("Office 文档 ZIP 读取越界。") }
        return UInt16(self[offset]) | UInt16(self[offset + 1]) << 8
    }
    func officeUInt32(_ offset: Int) throws -> UInt32 {
        guard offset >= 0, offset <= count - 4 else { throw DesktopDocumentImport.failure("Office 文档 ZIP 读取越界。") }
        return UInt32(self[offset]) | UInt32(self[offset + 1]) << 8 | UInt32(self[offset + 2]) << 16 | UInt32(self[offset + 3]) << 24
    }
}
