import CryptoKit
import SwiftUI
import UIKit

enum ChatDataImageLoadState: Sendable {
    case loading
    case success(UIImage)
    case failure

    static func resolve(urlString: String, maxPixelSize: Int? = nil) async -> ChatDataImageLoadState {
        await ChatDataImageLoader.shared.resolve(urlString: urlString, maxPixelSize: maxPixelSize)
    }

    static func rawData(from urlString: String) -> Data? {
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
        inFlight[key] = entry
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

    private func decodePreparedImage(urlString: String, maxPixelSize: Int?) async -> UIImage? {
        onDecode?()
        return await Task.detached(priority: .userInitiated) {
            ChatRenderProbe.measureUsIfSlow("us:data-image-decode", thresholdUs: 1_000) {
                guard let data = ChatDataImageLoadState.rawData(from: urlString) else {
                    return nil
                }
                let rawImage: UIImage?
                if let maxPixelSize {
                    rawImage = ChatImageEncoder.downsampledImage(from: data, maxPixelSize: maxPixelSize)
                } else {
                    rawImage = UIImage(data: data)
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


