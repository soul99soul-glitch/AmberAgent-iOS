import CryptoKit
import Foundation
import os
import SwiftUI
import UIKit
@preconcurrency import Shared

/// On-demand resolver for lazy `amber-blob://{conversationId}/{sha256}.{ext}` references
/// returned by `JsonConversationStorage(..., lazyBlobHydration: true)`.
///
/// Display paths resolve directly to the local `file://` URL and downsample via ImageIO
/// (`CGImageSourceCreateWithURL`) with zero Base64 round-trip. Model upload paths hydrate
/// only the surviving images right before network submission.
enum IOSConversationBlobResolver {
    static let schemePrefix = "amber-blob://"

    private static let allowedExtensions: [String: String] = [
        "png": "image/png",
        "jpeg": "image/jpeg",
        "gif": "image/gif",
        "webp": "image/webp",
        "heic": "image/heic",
        "mp4": "video/mp4",
        "mov": "video/quicktime",
        "webm": "video/webm",
        "mpeg": "video/mpeg",
        "3gp": "video/3gpp",
        "mp3": "audio/mpeg",
        "wav": "audio/wav",
        "aac": "audio/aac",
        "m4a": "audio/mp4",
        "ogg": "audio/ogg",
        "flac": "audio/flac",
        "weba": "audio/webm",
    ]

    private static let defaultBaseDirectory: URL = {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return documents.appendingPathComponent("conversations", isDirectory: true)
    }()

    private static let registeredDirectoriesLock = OSAllocatedUnfairLock(initialState: [URL]())

    static func registerBaseDirectory(_ url: URL) {
        let standardized = url.standardizedFileURL
        guard standardized != defaultBaseDirectory.standardizedFileURL else { return }
        registeredDirectoriesLock.withLock { directories in
            directories.removeAll { $0 == standardized }
            directories.insert(standardized, at: 0)
            if directories.count > 16 {
                directories.removeLast(directories.count - 16)
            }
        }
    }

    static func unregisterBaseDirectory(_ url: URL) {
        let standardized = url.standardizedFileURL
        registeredDirectoriesLock.withLock { directories in
            directories.removeAll { $0 == standardized }
        }
    }

    static func isBlobURL(_ raw: String) -> Bool {
        raw.hasPrefix(schemePrefix)
    }

    /// Parses `amber-blob://{conversationId}/{sha256}.{ext}` and validates both components
    /// against path traversal before returning `(conversationId, blobName, sha256, mimeType)`.
    private static func parse(_ raw: String) -> (conversationId: String, blobName: String, sha256: String, mimeType: String)? {
        guard raw.hasPrefix(schemePrefix) else { return nil }
        let body = raw.dropFirst(schemePrefix.count)
        guard let slash = body.firstIndex(of: "/") else { return nil }
        let convPart = String(body[..<slash])
        let namePart = String(body[body.index(after: slash)...])
        guard !namePart.contains("/"), UUID(uuidString: convPart) != nil else { return nil }
        guard let dot = namePart.lastIndex(of: ".") else { return nil }
        let sha = String(namePart[..<dot])
        let ext = String(namePart[namePart.index(after: dot)...])
        guard sha.count == 64,
              sha.unicodeScalars.allSatisfy({ ($0 >= "0" && $0 <= "9") || ($0 >= "a" && $0 <= "f") }),
              let mimeType = allowedExtensions[ext] else {
            return nil
        }
        return (convPart.lowercased(), namePart, sha, mimeType)
    }

    static func resolvedFileURL(from raw: String) -> URL? {
        guard let parsed = parse(raw) else { return nil }
        let blobDirName = "\(parsed.conversationId).blobs"
        let customDirs = registeredDirectoriesLock.withLock { $0 }
        let fm = FileManager.default
        for dir in customDirs {
            let candidate = dir.appendingPathComponent(blobDirName, isDirectory: true)
                .appendingPathComponent(parsed.blobName, isDirectory: false)
            if fm.fileExists(atPath: candidate.path) {
                return candidate
            }
        }
        let defaultCandidate = defaultBaseDirectory
            .appendingPathComponent(blobDirName, isDirectory: true)
            .appendingPathComponent(parsed.blobName, isDirectory: false)
        if fm.fileExists(atPath: defaultCandidate.path) {
            return defaultCandidate
        }
        return nil
    }

    static func mimeType(for blobURL: String) -> String? {
        parse(blobURL)?.mimeType
    }

    static func readVerifiedData(from blobURL: String) -> Data? {
        guard let parsed = parse(blobURL),
              let fileURL = resolvedFileURL(from: blobURL) else { return nil }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: fileURL.path, isDirectory: &isDirectory),
              !isDirectory.boolValue,
              let data = try? Data(contentsOf: fileURL),
              !data.isEmpty else {
            return nil
        }
        let actualSha = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        guard actualSha == parsed.sha256 else { return nil }
        return data
    }

    static func hydrateBlobURLToDataURL(_ blobURL: String) -> String? {
        guard let parsed = parse(blobURL),
              let data = readVerifiedData(from: blobURL) else { return nil }
        return "data:\(parsed.mimeType);base64,\(data.base64EncodedString())"
    }

    static func containsBlobURL(in messages: [UIMessage]) -> Bool {
        for message in messages {
            if containsBlobURL(in: message.parts) { return true }
        }
        return false
    }

    private static func containsBlobURL(in parts: [UIMessagePart]) -> Bool {
        for part in parts {
            if let image = part as? UIMessagePart.Image, isBlobURL(image.url) {
                return true
            }
            if let video = part as? UIMessagePart.Video, isBlobURL(video.url) {
                return true
            }
            if let audio = part as? UIMessagePart.Audio, isBlobURL(audio.url) {
                return true
            }
            if let tool = part as? UIMessagePart.Tool, containsBlobURL(in: tool.output) {
                return true
            }
        }
        return false
    }

    /// Hydrates only surviving `amber-blob://` image parts (top-level and nested tool outputs)
    /// to exact `data:` URLs for provider upload or vision OCR. Call off the main actor.
    static func hydrateMessagesForUpload(_ messages: [UIMessage]) -> [UIMessage] {
        guard containsBlobURL(in: messages) else { return messages }
        var cache: [String: String?] = [:]
        return messages.map { message in
            guard containsBlobURL(in: message.parts) else { return message }
            let hydratedParts = hydrateParts(message.parts, inToolOutput: false, cache: &cache)
            return UIMessage(
                id: message.id,
                role: message.role,
                parts: hydratedParts,
                annotations: message.annotations,
                createdAt: message.createdAt,
                finishedAt: message.finishedAt,
                modelId: message.modelId,
                usage: message.usage,
                translation: message.translation
            )
        }
    }

    private static func hydrateParts(
        _ parts: [UIMessagePart],
        inToolOutput: Bool,
        cache: inout [String: String?]
    ) -> [UIMessagePart] {
        parts.map { part in
            if let image = part as? UIMessagePart.Image, isBlobURL(image.url) {
                let hydrated: String?
                if let cached = cache[image.url] {
                    hydrated = cached
                } else {
                    let resolved = hydrateBlobURLToDataURL(image.url)
                    cache[image.url] = resolved
                    hydrated = resolved
                }
                if let dataURL = hydrated {
                    return UIMessagePart.Image(url: dataURL, metadata: image.metadata)
                }
                if inToolOutput {
                    return UIMessagePart.Text(text: IOSToolImageRequestBudget.missingBlobText, metadata: nil)
                }
                return UIMessagePart.Image(
                    url: ConversationBlobsKt.MISSING_BLOB_PLACEHOLDER_URL,
                    metadata: image.metadata
                )
            }
            if let video = part as? UIMessagePart.Video, isBlobURL(video.url) {
                let hydrated: String?
                if let cached = cache[video.url] {
                    hydrated = cached
                } else {
                    let resolved = hydrateBlobURLToDataURL(video.url)
                    cache[video.url] = resolved
                    hydrated = resolved
                }
                if let dataURL = hydrated {
                    return video.withUrl(newUrl: dataURL)
                }
                return UIMessagePart.Text(text: video.historicalPlaceholderText(earlier: false), metadata: nil)
            }
            if let audio = part as? UIMessagePart.Audio, isBlobURL(audio.url) {
                let hydrated: String?
                if let cached = cache[audio.url] {
                    hydrated = cached
                } else {
                    let resolved = hydrateBlobURLToDataURL(audio.url)
                    cache[audio.url] = resolved
                    hydrated = resolved
                }
                if let dataURL = hydrated {
                    return audio.withUrl(newUrl: dataURL)
                }
                return UIMessagePart.Text(text: audio.historicalPlaceholderText(earlier: false), metadata: nil)
            }
            if let tool = part as? UIMessagePart.Tool, containsBlobURL(in: tool.output) {
                let hydratedOutput = hydrateParts(tool.output, inToolOutput: true, cache: &cache)
                return PromptTranscript.shared.doCopyTool(tool: tool, input: tool.input, output: hydratedOutput)
            }
            return part
        }
    }
}

enum ChatDataImageLoadState: Sendable {
    case loading
    case success(UIImage)
    case failure

    static func resolve(urlString: String, maxPixelSize: Int? = nil) async -> ChatDataImageLoadState {
        await ChatDataImageLoader.shared.resolve(urlString: urlString, maxPixelSize: maxPixelSize)
    }

    static func rawData(from urlString: String) -> Data? {
        if IOSConversationBlobResolver.isBlobURL(urlString) {
            return IOSConversationBlobResolver.readVerifiedData(from: urlString)
        }
        guard let comma = urlString.firstIndex(of: ",") else { return nil }
        var payload = urlString[urlString.index(after: comma)...]
        return payload.withUTF8 { bytes in
            guard let start = bytes.baseAddress else { return Data() }
            // The decoder reads the borrowed input synchronously and owns the decoded bytes.
            let input = Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: start),
                             count: bytes.count, deallocator: .none)
            return Data(base64Encoded: input)
        }
    }
}

/// Decodes `data:image/...` URLs once off the main actor, keeps an in-memory
/// prepared bitmap cache bucketed by `(hash, maxPixelSize)`, and coalesces concurrent callers.
actor ChatDataImageLoader {
    static let shared = ChatDataImageLoader()

    private struct InFlightEntry {
        var waiters: [UUID: CheckedContinuation<UIImage?, Never>] = [:]
        let task: Task<Void, Never>
    }

    private let cache = NSCache<NSString, UIImage>()
    private var inFlight: [String: InFlightEntry] = [:]
    private let onDecode: (@Sendable () -> Void)?

    init(
        costLimit: Int = 48 * 1024 * 1024,
        onDecode: (@Sendable () -> Void)? = nil
    ) {
        self.onDecode = onDecode
        cache.totalCostLimit = costLimit
    }

    func clearMemoryCache() {
        cache.removeAllObjects()
    }

    func resolve(urlString: String, maxPixelSize: Int? = nil) async -> ChatDataImageLoadState {
        guard !Task.isCancelled else { return .failure }
        let normalizedPixelSize = maxPixelSize.flatMap { $0 > 0 ? $0 : nil }
        let key = Self.cacheKey(for: urlString, maxPixelSize: normalizedPixelSize)
        if let cached = cache.object(forKey: key as NSString) {
            return .success(cached)
        }
        let waiterID = UUID()
        let image = await withTaskCancellationHandler {
            await awaitDecodedImage(
                key: key,
                urlString: urlString,
                maxPixelSize: normalizedPixelSize,
                waiterID: waiterID
            )
        } onCancel: {
            Task { await self.cancelWaiter(key: key, waiterID: waiterID) }
        }
        guard !Task.isCancelled, let image else { return .failure }
        return .success(image)
    }

    private func awaitDecodedImage(
        key: String,
        urlString: String,
        maxPixelSize: Int?,
        waiterID: UUID
    ) async -> UIImage? {
        if let cached = cache.object(forKey: key as NSString) {
            return cached
        }
        if Task.isCancelled {
            return nil
        }
        return await withCheckedContinuation { continuation in
            var entry = inFlight[key] ?? InFlightEntry(
                task: Task { [weak self] in
                    let decoded = await self?.decodePreparedImage(
                        urlString: urlString,
                        maxPixelSize: maxPixelSize
                    )
                    await self?.finishInFlight(key: key, image: decoded)
                }
            )
            entry.waiters[waiterID] = continuation
            inFlight[key] = entry
        }
    }

    private func cancelWaiter(key: String, waiterID: UUID) {
        guard var entry = inFlight[key],
              let continuation = entry.waiters.removeValue(forKey: waiterID) else { return }
        if entry.waiters.isEmpty {
            inFlight.removeValue(forKey: key)
            entry.task.cancel()
        } else {
            inFlight[key] = entry
        }
        continuation.resume(returning: nil)
    }

    private func finishInFlight(key: String, image: UIImage?) {
        if let image {
            cache.setObject(image, forKey: key as NSString, cost: Self.pixelCost(of: image))
        }
        guard let entry = inFlight.removeValue(forKey: key) else { return }
        for continuation in entry.waiters.values {
            continuation.resume(returning: image)
        }
    }

    static let defaultMaxPixelSize = 2400

    private func decodePreparedImage(urlString: String, maxPixelSize: Int?) async -> UIImage? {
        onDecode?()
        let effectiveMaxPixelSize = maxPixelSize ?? Self.defaultMaxPixelSize
        return await Task.detached(priority: .userInitiated) {
            ChatRenderProbe.measureUsIfSlow("us:data-image-decode", thresholdUs: 1_000) {
                let rawImage: UIImage?
                if IOSConversationBlobResolver.isBlobURL(urlString) {
                    guard let fileURL = IOSConversationBlobResolver.resolvedFileURL(from: urlString) else {
                        return nil
                    }
                    rawImage = ChatImageEncoder.downsampledImage(from: fileURL, maxPixelSize: effectiveMaxPixelSize)
                } else {
                    guard let data = ChatDataImageLoadState.rawData(from: urlString) else {
                        return nil
                    }
                    rawImage = ChatImageEncoder.downsampledImage(from: data, maxPixelSize: effectiveMaxPixelSize)
                }
                guard let rawImage else { return nil }
                return rawImage.preparingForDisplay() ?? rawImage
            }
        }.value
    }

    private static func cacheKey(for urlString: String, maxPixelSize: Int?) -> String {
        var source = urlString
        let digest = source.withUTF8 { bytes in
            var hasher = SHA256()
            hasher.update(bufferPointer: UnsafeRawBufferPointer(bytes))
            return hasher.finalize()
        }
        let hash = digest.map { String(format: "%02x", $0) }.joined()
        if let maxPixelSize {
            return "data-image:\(hash):\(maxPixelSize)"
        }
        return "data-image:\(hash)"
    }

    private static func pixelCost(of image: UIImage) -> Int {
        if let cgImage = image.cgImage {
            return max(1, cgImage.bytesPerRow * cgImage.height)
        }
        let scale = image.scale
        return max(1, Int(image.size.width * scale * image.size.height * scale * 4))
    }
}


