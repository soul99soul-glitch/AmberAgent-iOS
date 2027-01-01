@preconcurrency import AVFoundation
import Foundation
import ImageIO
@preconcurrency import Shared
import UniformTypeIdentifiers

/// A request-only projection. Neither extracted frames nor converted audio belong in saved messages.
struct OutboundMedia: Sendable {
    static let maxBytes = 15 * 1_024 * 1_024
    static let unsupportedAudio = "ChatGPT 官方登录暂不支持音频附件，请切换到 OpenAI API Key 或 Gemini 模型。"
    static let unsupportedInput = "ChatGPT 官方登录不支持这类输入，请移除相关附件或切换到 OpenAI API Key。"

    static func videoName(_ name: String) -> String {
        let prefix = "amber-picked-"
        guard name.hasPrefix(prefix) else { return name }
        let stem = (name as NSString).deletingPathExtension
        guard UUID(uuidString: String(stem.dropFirst(prefix.count))) != nil else { return name }
        let ext = (name as NSString).pathExtension
        return ext.isEmpty ? "相册视频" : "相册视频." + ext
    }

    private let video: Bool
    private let audio: Bool
    private let extractFrames: Bool
    private let convertAudio: Bool

    @MainActor
    static func prepare(
        _ messages: [UIMessage], model: Model, provider: ProviderSetting?,
        modalities: [Modality]? = nil, localOnly: Bool = false
    ) async throws -> [UIMessage] {
        guard messages.contains(where: { $0.parts.contains { $0 is UIMessagePart.Video || $0 is UIMessagePart.Audio } })
        else { return messages }

        let inputs = (modalities ?? model.inputModalities).map(\.name)
        let openAI = provider as? ProviderSetting.OpenAI
        let login = openAI?.authMode == .codexOauth || openAI?.authMode == .chatgptSiwc
        let official = openAI.flatMap { URL(string: $0.baseUrl)?.host?.lowercased() } == "api.openai.com"
        let responses = login || openAI?.useResponseApi == true ||
            model.modelId.split(separator: "/").last?.lowercased().hasPrefix("muse-spark") == true
        let allowed = !localOnly && !(provider is ProviderSetting.Claude)
        let projection = OutboundMedia(
            video: allowed && inputs.contains("VIDEO") && (!official || responses),
            audio: allowed && openAI?.authMode != .chatgptSiwc && inputs.contains("AUDIO"),
            extractFrames: login, convertAudio: official || login
        )
        nonisolated(unsafe) let source = messages
        #if ENABLE_EXPERIMENTAL_TERMINAL_RUNTIMES
        let allowWatch = model.supportsToolCalls
        #else
        let allowWatch = false
        #endif
        let task = Task.detached(priority: .userInitiated) { try await projection.project(source, allowWatch: allowWatch) }
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }

    private func project(_ messages: [UIMessage], allowWatch: Bool) async throws -> [UIMessage] {
        let recent = messages.indices.filter { messages[$0].role == .user }.suffix(2)
        var result = messages
        for (index, message) in messages.enumerated() {
            guard message.parts.contains(where: { $0 is UIMessagePart.Video || $0 is UIMessagePart.Audio }) else { continue }
            var parts: [UIMessagePart] = []
            for part in message.parts {
                try Task.checkCancellation()
                let earlier = !recent.contains(index)
                let fallback: String
                if let clip = part as? UIMessagePart.Video {
                    fallback = clip.historicalPlaceholderText(earlier: earlier)
                } else if let sound = part as? UIMessagePart.Audio {
                    fallback = sound.historicalPlaceholderText(earlier: earlier)
                } else {
                    parts.append(part)
                    continue
                }
                #if ENABLE_EXPERIMENTAL_TERMINAL_RUNTIMES
                // The original message remains available to watch_video. Never inline a local-only attachment.
                let bytes = (part as? UIMessagePart.Video)?.fileSizeBytesValue()?.int64Value
                    ?? (part as? UIMessagePart.Audio)?.fileSizeBytesValue()?.int64Value ?? 0
                if bytes > Self.maxBytes {
                    parts.append(UIMessagePart.Text(text: fallback, metadata: nil))
                    continue
                }
                #endif
                if !earlier {
                    do {
                        if let clip = part as? UIMessagePart.Video, video, !clip.isMissingBlobPlaceholder() {
                            if extractFrames {
                                parts += try await frames(clip)
                            } else {
                                let url = try inline(clip.url, mime: clip.mime.isEmpty ? "video/mp4" : clip.mime)
                                parts.append(clip.withUrl(newUrl: url))
                            }
                            continue
                        }
                        if let sound = part as? UIMessagePart.Audio, audio, !sound.isMissingBlobPlaceholder() {
                            parts.append(try await audioPart(sound))
                            continue
                        }
                    } catch {
                        try Task.checkCancellation()
                        if index == recent.last {
                            #if ENABLE_EXPERIMENTAL_TERMINAL_RUNTIMES
                            guard allowWatch, convertAudio, let sound = part as? UIMessagePart.Audio,
                                  (sound.durationSecondsValue()?.doubleValue ?? 0) > 180 else { throw error }
                            #else
                            throw error
                            #endif
                        }
                    }
                }
                parts.append(UIMessagePart.Text(text: fallback, metadata: nil))
            }
            result[index] = UIMessage(
                id: message.id, role: message.role, parts: parts, annotations: message.annotations,
                createdAt: message.createdAt, finishedAt: message.finishedAt,
                modelId: message.modelId, usage: message.usage, translation: message.translation
            )
        }
        return result
    }

    private func inline(_ source: String, mime: String) throws -> String {
        if source.hasPrefix("data:") || source.hasPrefix("https://") || source.hasPrefix("http://") { return source }
        let url = try Self.localFile(source)
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        guard !data.isEmpty, data.count <= Self.maxBytes else { throw MediaError("媒体文件为空或超过 15 MB。") }
        return "data:\(mime.prefix { $0 != ";" });base64,\(data.base64EncodedString())"
    }

    private static func localFile(_ source: String) throws -> URL {
        guard let url = URL(string: source), url.isFileURL else { throw MediaError("无法读取本地媒体附件。") }
        if let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > Self.maxBytes {
            throw MediaError("媒体附件超过 15 MB 上限，请压缩后再发送。")
        }
        return url
    }

    private static func assetFile(_ source: String, extension ext: String) throws -> URL {
        guard source.hasPrefix("data:") else { return try Self.localFile(source) }
        guard let marker = source.range(of: ";base64,"),
              let data = Data(base64Encoded: String(source[marker.upperBound...])),
              !data.isEmpty, data.count <= Self.maxBytes else { throw MediaError("媒体附件损坏或超过 15 MB。") }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension(ext)
        try data.write(to: url, options: .atomic)
        return url
    }

    private func audioPart(_ part: UIMessagePart.Audio) async throws -> UIMessagePart.Audio {
        let mime = part.mime.lowercased().components(separatedBy: ";")[0]
        let ext = (part.fileName as NSString).pathExtension.lowercased()
        let isWav = ["audio/wav", "audio/x-wav", "audio/wave", "audio/vnd.wave"].contains(mime)
        let isMP3 = mime == "audio/mp3" || mime == "audio/mpeg"
        if convertAudio && !isWav && !isMP3 && !["wav", "mp3"].contains(ext) {
            let url = try Self.assetFile(part.url, extension: ext.isEmpty ? "m4a" : ext)
            defer { if part.url.hasPrefix("data:") { try? FileManager.default.removeItem(at: url) } }
            guard let wav = try await wavAudio(AVURLAsset(url: url)) else {
                throw MediaError("未找到音轨或音频超过 3 分钟，请剪短后再发送。")
            }
            return wav
        }
        let type = isWav ? "audio/wav" : (isMP3 || mime.isEmpty ? "audio/mpeg" : mime)
        return part.withUrl(newUrl: try inline(part.url, mime: type))
    }

    private func frames(_ video: UIMessagePart.Video) async throws -> [UIMessagePart] {
        let url = try Self.assetFile(video.url, extension: video.mime == "video/quicktime" ? "mov" : "mp4")
        defer { if video.url.hasPrefix("data:") { try? FileManager.default.removeItem(at: url) } }
        let asset = AVURLAsset(url: url)
        let seconds = try await asset.load(.duration).seconds
        guard seconds.isFinite, seconds > 0 else { throw MediaError("无法读取视频时长。") }
        let samples = try await sampleFrames(asset, start: 0, seconds: seconds)
        let count = samples.count
        var parts: [UIMessagePart] = []
        for sample in samples {
            parts.append(UIMessagePart.Text(text: String(format: "%.2f 秒", sample.time), metadata: nil))
            parts.append(UIMessagePart.Image(url: sample.image, metadata: nil))
        }
        let track = audio ? try await wavAudio(asset) : nil
        let summary = "视频「\(Self.videoName(video.displayFileName()))」，共 \(String(format: "%.1f", seconds)) 秒，按时间采样 \(count) 帧，"
            + (track == nil ? "仅画面关键帧，不含声音。" : "附原视频音轨。")
        parts.insert(UIMessagePart.Text(text: summary, metadata: nil), at: 0)
        if let track { parts.append(track) }
        return parts
    }

    struct Sample: Sendable {
        let time: Double
        let image: String
    }

    private func sampleFrames(_ asset: AVAsset, start: Double, seconds: Double) async throws -> [Sample] {
        let count = Int(min(12, max(6, ceil(seconds / 8))))
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 1024, height: 1024)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        var samples: [Sample] = []
        for i in 0..<count {
            try Task.checkCancellation()
            let time = CMTime(seconds: start + seconds * (Double(i) + 0.5) / Double(count), preferredTimescale: 600)
            let (image, actual) = try await generator.image(at: time)
            let jpeg = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(jpeg, UTType.jpeg.identifier as CFString, 1, nil)
            else { throw MediaError("无法编码视频画面。") }
            CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.72] as CFDictionary)
            guard CGImageDestinationFinalize(destination) else { throw MediaError("无法编码视频画面。") }
            samples.append(Sample(time: actual.seconds, image: "data:image/jpeg;base64," + jpeg.base64EncodedString()))
        }
        return samples
    }

    #if ENABLE_EXPERIMENTAL_TERMINAL_RUNTIMES
    static func offlineTranscript(source: String, mime: String, range: Range<Int>?) async throws -> String {
        let resolved = IOSConversationBlobResolver.resolvedFileURL(from: source)?.absoluteString ?? source
        let url = try inspectionFile(resolved, mime: mime)
        defer { if resolved.hasPrefix("data:") { try? FileManager.default.removeItem(at: url) } }
        let result = try await TinyASREngine.shared.transcribe(url, start: Double(range?.lowerBound ?? 0),
                                                              end: range.map { Double($0.upperBound) })
        return result.text
    }

    private static func inspectionFile(_ resolved: String, mime: String) throws -> URL {
        // Only watch_video can stream large files. Inline data and model uploads retain their limits.
        if let file = URL(string: resolved), file.isFileURL { return file }
        return try assetFile(resolved, extension: UTType(mimeType: mime)?.preferredFilenameExtension ?? "mp4")
    }
    #endif

    static func inspectVideo(source: String, mime: String, start: Int?, end: Int?, frames: Bool, audio: Bool)
        async throws -> (seconds: Double, samples: [Sample], wav: Data?, subtitles: String?) {
        let media = OutboundMedia(video: true, audio: audio, extractFrames: frames, convertAudio: true)
        let resolved = IOSConversationBlobResolver.resolvedFileURL(from: source)?.absoluteString ?? source
        #if ENABLE_EXPERIMENTAL_TERMINAL_RUNTIMES
        let url = try inspectionFile(resolved, mime: mime)
        let audio = audio && ((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? Int.max) <= maxBytes
        #else
        let ext = UTType(mimeType: mime)?.preferredFilenameExtension ?? "mp4"
        let url = try assetFile(resolved, extension: ext)
        #endif
        defer { if resolved.hasPrefix("data:") { try? FileManager.default.removeItem(at: url) } }
        let asset = AVURLAsset(url: url)
        let seconds = try await asset.load(.duration).seconds
        guard seconds.isFinite, seconds > 0 else { throw MediaError("无法读取视频时长。") }
        let focus = VideoReading.Focus.parse(nil, start: start, end: end)
        let section = focus.extraction(duration: nil)
        let from = Double(section?.lowerBound ?? 0)
        let until = min(seconds, section.map { Double($0.upperBound) } ?? seconds)
        guard focus != .invalid, until > from else { throw MediaError("音视频时间范围无效。") }
        let range = CMTimeRange(start: CMTime(seconds: from, preferredTimescale: 600),
                                duration: CMTime(seconds: until - from, preferredTimescale: 600))
        let subtitles = try? await embeddedSubtitles(asset, range: range)
        let wav = audio && subtitles == nil ? try? await media.wavData(asset, range: section == nil ? nil : range) : nil
        try Task.checkCancellation()
        var samples: [Sample] = []
        if frames && until > from {
            samples = (try? await media.sampleFrames(asset, start: from, seconds: min(60, until - from))) ?? []
        }
        try Task.checkCancellation()
        return (seconds, samples, wav, subtitles)
    }

    // MP4/MOV timed text starts with a big-endian byte count. Ignore trailing style boxes.
    static func embeddedSubtitles(_ asset: AVAsset, range: CMTimeRange? = nil) async throws -> String? {
        guard let track = try await asset.loadTracks(withMediaType: .subtitle).first,
              try await track.load(.formatDescriptions).first?.mediaSubType.rawValue == kCMSubtitleFormatType_3GText
        else { return nil }
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        if let range { reader.timeRange = range }
        guard reader.canAdd(output) else { return nil }
        reader.add(output)
        guard reader.startReading() else { return nil }
        var lines = [String]()
        var bytes = 0
        while let sample = output.copyNextSampleBuffer() {
            try Task.checkCancellation()
            let time = sample.presentationTimeStamp.seconds
            guard (0...31_536_000).contains(time), let block = sample.dataBuffer, block.dataLength >= 2 else { continue }
            var count: UInt16 = 0
            guard CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: 2, destination: &count) == noErr else { return nil }
            let length = Int(count.bigEndian)
            guard length > 0, length <= block.dataLength - 2 else { continue }
            var data = Data(count: length)
            guard data.withUnsafeMutableBytes({ CMBlockBufferCopyDataBytes(block, atOffset: 2, dataLength: length,
                    destination: $0.baseAddress!) }) == noErr else { return nil }
            let utf16 = data.starts(with: [0xfe, 0xff]) || data.starts(with: [0xff, 0xfe])
            guard let text = String(data: data, encoding: utf16 ? .utf16 : .utf8)?
                .split(whereSeparator: \.isWhitespace).joined(separator: " "), !text.isEmpty else { continue }
            lines.append(String(format: "[%02d:%02d] ", Int(time) / 60, Int(time) % 60) + text)
            bytes += length + 12
            if bytes >= 4 * 1024 * 1024 { break }
        }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }

    #if os(macOS)
    // 150 seconds of mono PCM16 at 16 kHz is ~6.4 MB after Base64, below the 10 MB limit.
    static func transcribeWindows(_ file: URL, recognize: @Sendable (Data, Int) async throws -> String) async throws -> String {
        let asset = AVURLAsset(url: file)
        let seconds = try await asset.load(.duration).seconds
        guard seconds.isFinite, seconds > 0, seconds <= 31_536_000 else { throw MediaError("无法读取音轨时长。") }
        let media = OutboundMedia(video: false, audio: true, extractFrames: false, convertAudio: true)
        var lines = [String]()
        for start in stride(from: 0, to: Int(ceil(seconds)), by: 150) {
            try Task.checkCancellation()
            let range = CMTimeRange(start: CMTime(seconds: Double(start), preferredTimescale: 16000),
                                    duration: CMTime(seconds: min(150, seconds - Double(start)), preferredTimescale: 16000))
            guard let wav = try await media.wavData(asset, range: range) else { throw MediaError("无法读取音轨。") }
            lines.append(try await recognize(wav, start))
        }
        return lines.joined(separator: "\n")
    }
    #endif

    private func wavAudio(_ asset: AVAsset) async throws -> UIMessagePart.Audio? {
        guard let wav = try await wavData(asset) else { return nil }
        return UIMessagePart.Audio(url: "data:audio/wav;base64," + wav.base64EncodedString(),
                                   fileName: "audio.wav", mime: "audio/wav", metadata: nil)
    }

    private func wavData(_ asset: AVAsset, range: CMTimeRange? = nil) async throws -> Data? {
        guard let track = try await asset.loadTracks(withMediaType: .audio).first else { return nil }
        let trackRange = try await track.load(.timeRange)
        let selected = range.map { CMTimeRangeGetIntersection($0, otherRange: trackRange) } ?? trackRange
        guard selected.duration.seconds > 0, selected.duration.seconds <= 180 else { return nil }
        let reader = try AVAssetReader(asset: asset)
        if range != nil { reader.timeRange = selected }
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16_000, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false
        ])
        guard reader.canAdd(output) else { throw MediaError("无法读取音轨。") }
        reader.add(output)
        guard reader.startReading() else { throw MediaError("无法开始转换音轨。") }
        var pcm = Data()
        while let sample = output.copyNextSampleBuffer() {
            try Task.checkCancellation()
            guard let block = CMSampleBufferGetDataBuffer(sample) else { throw MediaError("音轨数据不完整。") }
            let length = CMBlockBufferGetDataLength(block)
            if length == 0 { continue }
            guard pcm.count + length <= 180 * 32_000 else { reader.cancelReading(); return nil }
            let offset = pcm.count
            pcm.count += length
            let status = pcm.withUnsafeMutableBytes { bytes in
                CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: bytes.baseAddress!.advanced(by: offset))
            }
            guard status == noErr else { throw MediaError("音轨数据不完整。") }
        }
        guard reader.status == .completed else { throw MediaError("音轨转换失败。") }
        guard !pcm.isEmpty else { return nil }
        var wav = Data("RIFF".utf8)
        func append<T: FixedWidthInteger>(_ value: T) {
            withUnsafeBytes(of: value.littleEndian) { wav.append(contentsOf: $0) }
        }
        append(UInt32(pcm.count + 36))
        wav.append(contentsOf: "WAVEfmt ".utf8)
        append(UInt32(16))
        append(UInt16(1))
        append(UInt16(1))
        append(UInt32(16_000))
        append(UInt32(32_000))
        append(UInt16(2))
        append(UInt16(16))
        wav.append(contentsOf: "data".utf8)
        append(UInt32(pcm.count))
        wav.append(pcm)
        return wav
    }

    private struct MediaError: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }
}

// Resolve generated files only after the engine has persisted its lightweight request snapshot.
extension OutboundMedia {
    static func generatedImages(_ messages: [UIMessage], model: Model) async throws -> [UIMessage] {
        let modalities = model.inputModalities.isEmpty
            ? ModelRegistry.shared.MODEL_INPUT_MODALITIES.getData(modelId: model.modelId) as? [Modality] ?? []
            : model.inputModalities
        return try await generatedImages(messages, vision: modalities.contains(.image))
    }

    @concurrent static func generatedImages(_ messages: [UIMessage], vision: Bool) async throws -> [UIMessage] {
        var projected = messages
        var users = 0
        var remaining = 4
        for index in messages.indices.reversed() {
            let message = messages[index]
            if message.role == .user { users += 1 }
            guard message.role == .assistant else { continue }
            var parts = message.parts
            var changed = false
            for position in parts.indices.reversed() {
                guard let tool = parts[position] as? UIMessagePart.Tool, tool.toolName == "generate_image" else { continue }
                let images = tool.output.compactMap { $0 as? UIMessagePart.Image }
                guard !images.isEmpty else { continue }
                try Task.checkCancellation()
                var previews = [UIMessagePart]()
                if vision && users < 2 {
                    for image in images.prefix(remaining) {
                        remaining -= 1
                        guard let data = generatedPreview(image.url) else { continue }
                        previews.append(UIMessagePart.Image(url: data, metadata: nil))
                    }
                }
                var output = tool.output.filter { !($0 is UIMessagePart.Image) }
                let note = vision ? "仅能查看随回执发送的预览图。" : "当前主模型不支持看图，仅提供元信息与图片引用。"
                if let i = output.firstIndex(where: { $0 is UIMessagePart.Text }),
                   let text = output[i] as? UIMessagePart.Text,
                   var receipt = try? JSONSerialization.jsonObject(with: Data(text.text.utf8)) as? [String: Any] {
                    receipt["preview_count"] = previews.count
                    if previews.count < images.count { receipt["preview_note"] = note }
                    let data = try JSONSerialization.data(withJSONObject: receipt, options: [.sortedKeys, .withoutEscapingSlashes])
                    output[i] = UIMessagePart.Text(text: String(decoding: data, as: UTF8.self), metadata: text.metadata)
                } else if previews.isEmpty {
                    output.append(UIMessagePart.Text(text: note, metadata: nil))
                }
                parts[position] = PromptTranscript.shared.doCopyTool(tool: tool, input: tool.input, output: output + previews)
                changed = true
            }
            if changed {
                projected[index] = UIMessage(id: message.id, role: message.role, parts: parts, annotations: message.annotations,
                    createdAt: message.createdAt, finishedAt: message.finishedAt, modelId: message.modelId,
                    usage: message.usage, translation: message.translation)
            }
        }
        return projected
    }

    private static func generatedPreview(_ raw: String) -> String? {
        guard raw.hasPrefix(ChatGeneratedImageURL.scheme + "://image-generation/"),
              let file = ChatGeneratedImageURL.resolvedImageURL(from: raw),
              file.resolvingSymlinksInPath().deletingLastPathComponent().path ==
                ChatGeneratedImageURL.generatedImageDirectory.resolvingSymlinksInPath().path,
              let info = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
              info.isRegularFile == true, info.isSymbolicLink == false, let size = info.fileSize, size <= 32 * 1024 * 1024,
              let source = CGImageSourceCreateWithURL(file as CFURL, nil) else { return nil }
        for side in [1024, 640] {
            guard let sample = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: side
            ] as CFDictionary) else { return nil }
            let bytes = NSMutableData()
            guard let writer = CGImageDestinationCreateWithData(bytes, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
            CGImageDestinationAddImage(writer, sample, [kCGImageDestinationLossyCompressionQuality: 0.75] as CFDictionary)
            if CGImageDestinationFinalize(writer), bytes.length <= 512 * 1024 {
                return "data:image/jpeg;base64," + bytes.base64EncodedString()
            }
        }
        return nil
    }
}
