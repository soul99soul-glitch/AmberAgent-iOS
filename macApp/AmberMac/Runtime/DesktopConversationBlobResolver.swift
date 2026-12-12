import Foundation
import os

/// Resolves lazy `amber-blob://{conversationId}/{sha256}.{ext}` references returned by
/// `SqliteConversationStorage(lazyBlobHydration: true)` to local `.blobs` files on disk
/// without Base64 round-trips.
enum DesktopConversationBlobResolver {
    static let schemePrefix = "amber-blob://"

    private static let lock = OSAllocatedUnfairLock<[URL]>(initialState: [])

    static func register(directory: URL) {
        let standardized = directory.standardizedFileURL
        lock.withLock { directories in
            directories.removeAll { $0 == standardized }
            directories.insert(standardized, at: 0)
            if directories.count > 16 {
                directories.removeLast(directories.count - 16)
            }
        }
    }

    static func resolvedFileURL(from raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix(schemePrefix) else { return nil }
        let body = String(trimmed.dropFirst(schemePrefix.count))
        let parts = body.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        let conversationID = String(parts[0]).lowercased()
        let fileName = String(parts[1])
        guard UUID(uuidString: conversationID) != nil, isValidBlobFileName(fileName) else { return nil }

        let candidates = lock.withLock { $0 }
        let fallbackRoot = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Amber", isDirectory: true)
            .appendingPathComponent("conversations", isDirectory: true)

        var searchRoots = candidates
        if let fallbackRoot, !searchRoots.contains(fallbackRoot.standardizedFileURL) {
            searchRoots.append(fallbackRoot.standardizedFileURL)
        }

        for root in searchRoots {
            let fileURL = root
                .appendingPathComponent("\(conversationID).blobs", isDirectory: true)
                .appendingPathComponent(fileName, isDirectory: false)
            if FileManager.default.fileExists(atPath: fileURL.path) {
                return fileURL
            }
        }
        return nil
    }

    private static func isValidBlobFileName(_ name: String) -> Bool {
        guard !name.isEmpty, !name.contains(".."), !name.contains("/"), !name.contains("\\") else { return false }
        let components = name.split(separator: ".", omittingEmptySubsequences: false)
        guard components.count == 2 else { return false }
        let hash = components[0]
        let ext = components[1]
        guard hash.count == 64, hash.allSatisfy({ $0.isHexDigit }) else { return false }
        // Match ConversationBlobs.kt for both restored media and inline images.
        return ["png", "jpeg", "gif", "webp", "heic", "mp4", "mov", "webm", "mpeg", "3gp",
                "mp3", "wav", "aac", "m4a", "ogg", "flac", "weba"].contains(String(ext))
    }
}
