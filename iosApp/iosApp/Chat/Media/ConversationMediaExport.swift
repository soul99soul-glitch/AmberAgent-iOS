import Foundation

/// Inline portable attachments in the backup copy. Never follow arbitrary local paths from imported JSON.
enum ConversationMediaExport {
    static func inliningAttachments(in document: String, directory: URL) throws -> String {
        guard document.contains("file:"), document.contains(directory.lastPathComponent) else { return document }
        typealias Object = [String: Any]
        guard var root = try JSONSerialization.jsonObject(with: Data(document.utf8)) as? Object,
              var nodes = root["messageNodes"] as? [Object] else { return document }
        let prefix = directory.resolvingSymlinksInPath().standardizedFileURL.path + "/"
        var changed = false
        for n in nodes.indices {
            guard var messages = nodes[n]["messages"] as? [Object] else { continue }
            for m in messages.indices {
                guard var parts = messages[m]["parts"] as? [Object] else { continue }
                for p in parts.indices {
                    guard let type = parts[p]["type"] as? String, type == "audio" || type == "video",
                          let url = parts[p]["url"] as? String, url.hasPrefix("file:"),
                          let file = URL(string: url), file.isFileURL, file.host?.isEmpty != false else { continue }
                    let local = file.resolvingSymlinksInPath().standardizedFileURL
                    guard local.path.hasPrefix(prefix) else { continue }
                    let info: URLResourceValues
                    do {
                        info = try local.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
                    } catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError {
                        // A previously removed attachment must not prevent backing up the remaining history.
                        continue
                    }
                    guard info.isRegularFile == true, let size = info.fileSize, size > 0 else {
                        throw IOSSyncBackupError.invalidArchive("无法备份媒体文件「\(local.lastPathComponent)」，请检查文件是否可用及大小。")
                    }
                    // Keep the local reference for oversized media without aborting the rest of the archive.
                    if size > OutboundMedia.maxBytes { continue }
                    let mime = parts[p]["mime"] as? String ?? (type == "audio" ? "audio/mpeg" : "video/mp4")
                    let data = try Data(contentsOf: local, options: .mappedIfSafe)
                    parts[p]["url"] = "data:\(mime);base64,\(data.base64EncodedString())"
                    changed = true
                }
                messages[m]["parts"] = parts
            }
            nodes[n]["messages"] = messages
        }
        guard changed else { return document }
        root["messageNodes"] = nodes
        return String(decoding: try JSONSerialization.data(withJSONObject: root, options: .withoutEscapingSlashes), as: UTF8.self)
    }
}
