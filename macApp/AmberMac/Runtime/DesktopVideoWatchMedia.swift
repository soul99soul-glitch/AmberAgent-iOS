@preconcurrency import AVFoundation
import CoreText
import Foundation
import ImageIO
import UniformTypeIdentifiers

extension DesktopVideoWatchService {
    struct Job: Sendable {
        let url: URL
        let folder: URL
        let binaries: Binaries

        // Direct argv only. Ignore user configs (including cookies and exec hooks).
        private func download(_ arguments: [String], timeout: Double = 35) async throws -> Data {
            guard let downloader = binaries.downloader else { throw Failure.unavailable }
            var options = ["--ignore-config", "--no-plugin-dirs", "--no-cache-dir", "--no-playlist", "--playlist-items", "1",
                           "--no-progress", "--socket-timeout", "8", "--retries", "1", "--extractor-retries", "1"]
            if let ffmpeg = binaries.ffmpeg { options += ["--ffmpeg-location", ffmpeg.path] }
            return try await command(downloader, options + arguments + ["--", url.absoluteString], timeout: timeout)
        }

        private func command(_ executable: URL, _ arguments: [String], timeout: Double = 15) async throws -> Data {
            try await Self.run(executable, arguments, in: folder, timeout: timeout)
        }

        static func run(_ executable: URL, _ arguments: [String], in folder: URL, timeout: Double,
                        modelDirectory: URL? = nil) async throws -> Data {
            try Task.checkCancellation()
            let output = folder.appendingPathComponent("stdout")
            try Data().write(to: output)
            let handle = try FileHandle(forWritingTo: output)
            defer { try? handle.close() }
            let process = Process()
            process.currentDirectoryURL = folder
            process.executableURL = executable
            process.arguments = arguments
            process.standardOutput = handle
            process.standardError = FileHandle.nullDevice
            process.standardInput = FileHandle.nullDevice
            process.environment = ["HOME": folder.path, "TMPDIR": folder.path,
                                   "PATH": (ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin") + ":/opt/homebrew/bin:/usr/local/bin"]
            if let modelDirectory { process.environment?["TINYASR_MODEL_DIR"] = modelDirectory.path }
            let deadline = ContinuousClock.now.advanced(by: .seconds(timeout))
            try process.run()
            defer {
                if process.isRunning {
                    let pid = process.processIdentifier
                    // yt-dlp may have launched ffmpeg in its own process group.
                    kill(getpgid(pid) == pid ? -pid : pid, SIGKILL)
                    process.waitUntilExit()
                }
            }
            while process.isRunning {
                do {
                    try await Task.sleep(for: .milliseconds(100))
                    guard ContinuousClock.now < deadline, Self.size(output) <= 12 * 1024 * 1024 else { throw Failure.unavailable }
                } catch {
                    if modelDirectory != nil, process.isRunning {
                        // Let the installer discard its temporary file before the hard stop above.
                        process.terminate()
                        await Task.detached {
                            for _ in 0..<20 where process.isRunning { try? await Task.sleep(for: .milliseconds(50)) }
                        }.value
                    }
                    throw error
                }
                if modelDirectory != nil { continue } // A model download is not a 25 MiB media attachment.
                for file in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.fileSizeKey]) {
                    guard Self.size(file) <= mediaLimit else { throw Failure.unavailable }
                }
            }
            guard process.terminationStatus == 0, Self.size(output) <= 12 * 1024 * 1024 else { throw Failure.unavailable }
            return try Data(contentsOf: output)
        }

        private static func size(_ file: URL) -> Int {
            (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        }

        func metadata() async throws -> Metadata {
            let data = try await download(["--dump-single-json", "--skip-download"], timeout: 22)
            return try JSONDecoder().decode(Metadata.self, from: data)
        }

        func subtitles(_ metadata: Metadata) async -> String? {
            let tracks = [metadata.subtitles ?? [:], metadata.automatic_captions ?? [:]]
            let formats = ["json3", "vtt", "srt", "json"]
            var attempts = 0
            for language in ["zh-Hans", "zh-CN", "zh", "ai-zh", "zh-Hant", "en", "en-US", "en-orig"] {
                for list in tracks {
                    guard let key = list.keys.first(where: { $0.lowercased() == language.lowercased() }),
                          let entries = list[key] else { continue }
                    for format in formats {
                        guard let track = entries.first(where: { $0.ext == format }) else { continue }
                        guard attempts < 3, !Task.isCancelled else { return nil }
                        attempts += 1
                        do {
                            let data: Data
                            if let inline = track.data {
                                data = Data(inline.utf8)
                            } else {
                                guard let raw = track.url, let address = URL(string: raw) else { continue }
                                var request = URLRequest(url: address, timeoutInterval: 8)
                                request.httpShouldHandleCookies = false
                                if let host = url.host, let scheme = url.scheme {
                                    request.setValue("\(scheme)://\(host)/", forHTTPHeaderField: "Referer")
                                }
                                let (response, body) = try await IOSURLSessionSearchHTTPTransport()
                                    .sendPublic(request, maximumResponseBytes: 4 * 1024 * 1024)
                                guard response.statusCode == 200 else { continue }
                                data = body
                            }
                            let text = parseSubtitles(data)
                            if !text.isEmpty { return text }
                        } catch { continue }
                    }
                }
            }
            return nil
        }

        func duration() async -> Int? {
            if let probe = binaries.ffprobe,
               let data = try? await command(probe, ["-v", "error", "-protocol_whitelist", "file", "-show_entries",
                                                     "format=duration", "-of", "csv=p=0", url.path]),
               let number = Double(String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)) {
                return seconds(ceil(number))
            }
            return seconds(try? await AVURLAsset(url: url).load(.duration).seconds.rounded(.up))
        }

        func localSubtitles() async -> String? {
            guard let ffmpeg = binaries.ffmpeg,
                  let data = try? await command(ffmpeg, ["-nostdin", "-protocol_whitelist", "file", "-i", url.path,
                                                         "-map", "0:s:0", "-f", "srt", "pipe:1"]) else {
                return try? await OutboundMedia.embeddedSubtitles(AVURLAsset(url: url))
            }
            let text = parseSubtitles(data)
            return text.isEmpty ? nil : text
        }

        private func encodeAudio(_ input: URL, to audio: URL, ffmpeg: URL, range: Range<Int>?) async throws {
            var args = ["-nostdin", "-protocol_whitelist", "file"]
            if let range { args += ["-ss", String(range.lowerBound)] }
            args += ["-i", input.path]
            if let range { args += ["-t", String(range.count)] }
            args += ["-vn", "-ac", "1", "-ar", "16000", "-c:a", "aac", "-b:a", "48k", audio.path]
            _ = try await command(ffmpeg, args, timeout: 45)
        }

        // yt-dlp can fall back to WebM/Opus. AVAssetReader needs an Apple-readable track.
        func localASRAudio(_ input: URL) async throws -> URL {
            guard ["webm", "opus", "ogg", "mka"].contains(input.pathExtension.lowercased()),
                  let ffmpeg = binaries.ffmpeg else { return input }
            if let existing = try? outputFile("normalized") { return existing }
            try await encodeAudio(input, to: folder.appendingPathComponent("normalized.m4a"), ffmpeg: ffmpeg, range: nil)
            return try outputFile("normalized")
        }

        func audio(range: Range<Int>? = nil) async throws -> URL {
            let audio = folder.appendingPathComponent("audio.m4a")
            if url.isFileURL {
                if let ffmpeg = binaries.ffmpeg {
                    try await encodeAudio(url, to: audio, ffmpeg: ffmpeg, range: range)
                } else {
                    let asset = AVURLAsset(url: url)
                    guard try await !asset.loadTracks(withMediaType: .audio).isEmpty,
                          let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetAppleM4A) else {
                        throw Failure.unavailable
                    }
                    if let range {
                        session.timeRange = CMTimeRange(start: CMTime(seconds: Double(range.lowerBound), preferredTimescale: 600),
                                                        duration: CMTime(seconds: Double(range.count), preferredTimescale: 600))
                    }
                    session.fileLengthLimit = Int64(mediaLimit)
                    try await session.export(to: audio, as: .m4a)
                }
            } else {
                var options = ["-f", "ba[ext=m4a]/ba/worstaudio"]
                if let range {
                    guard binaries.ffmpeg != nil else { throw Failure.unavailable }
                    options += ["--download-sections", "*\(range.lowerBound)-\(range.upperBound)"]
                }
                _ = try await download(options + ["--max-filesize", "25M", "-o", "audio.%(ext)s"])
            }
            return try outputFile("audio")
        }

        private func outputFile(_ stem: String) throws -> URL {
            let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.fileSizeKey])
            guard let file = files.first(where: { $0.deletingPathExtension().lastPathComponent == stem }),
                  (1...mediaLimit).contains(Self.size(file)) else { throw Failure.unavailable }
            return file
        }

        func contactSheet(start: Int, end: Int) async throws -> Data {
            var file = url
            var offset = start
            if !url.isFileURL {
                let format: [String]
                if binaries.ffmpeg != nil {
                    format = ["-f", "bv[height<=480]/b[height<=480]/wv/w", "--download-sections", "*\(start)-\(end)"]
                    offset = 0
                } else {
                    // yt-dlp section downloads require ffmpeg. Only allow a known-small MP4 in its absence.
                    format = ["-f", "bv[ext=mp4][height<=480][filesize<=25M]/b[ext=mp4][height<=480][filesize<=25M]"]
                }
                _ = try await download(format + ["--max-filesize", "25M", "-o", "video.%(ext)s"])
                file = try outputFile("video")
            }
            let generator = AVAssetImageGenerator(asset: AVURLAsset(url: file))
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 480, height: 270)
            generator.requestedTimeToleranceBefore = CMTime(seconds: 0.15, preferredTimescale: 600)
            generator.requestedTimeToleranceAfter = generator.requestedTimeToleranceBefore
            var images: [(CGImage, String)] = []
            for index in 0..<9 {
                try Task.checkCancellation()
                let delta = Double(end - start) * (Double(index) + 0.25) / 9
                let time = Double(offset) + delta
                if let ffmpeg = binaries.ffmpeg {
                    guard let data = try? await command(ffmpeg, ["-nostdin", "-protocol_whitelist", "file", "-ss", String(time),
                        "-i", file.path, "-frames:v", "1", "-vf", "scale=480:270:force_original_aspect_ratio=decrease",
                        "-f", "image2pipe", "-vcodec", "mjpeg", "pipe:1"], timeout: 5),
                          let source = CGImageSourceCreateWithData(data as CFData, nil),
                          let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { continue }
                    images.append((image, timestamp(start + Int(delta))))
                } else if let frame = try? await generator.image(at: CMTime(seconds: time, preferredTimescale: 600)) {
                    images.append((frame.image, timestamp(max(0, Int(frame.actualTime.seconds)))))
                }
            }
            try Task.checkCancellation()
            return try Self.grid(images)
        }

        private static func grid(_ images: [(CGImage, String)]) throws -> Data {
            guard images.count >= 6, let context = CGContext(data: nil, width: 1440, height: 810, bitsPerComponent: 8,
                bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
            else { throw Failure.unavailable }
            for (index, item) in images.enumerated() {
                let x = CGFloat(index % 3 * 480), y = CGFloat((2 - index / 3) * 270)
                let width = CGFloat(item.0.width), height = CGFloat(item.0.height)
                let scale = min(480 / width, 270 / height)
                context.draw(item.0, in: CGRect(x: x + (480 - width * scale) / 2, y: y + (270 - height * scale) / 2,
                                               width: width * scale, height: height * scale))
                context.setFillColor(gray: 0, alpha: 0.8)
                context.fill(CGRect(x: x, y: y, width: 100, height: 26))
                let label = NSAttributedString(string: item.1, attributes: [
                    NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateWithName("Menlo" as CFString, 18, nil),
                    NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 1, alpha: 1)])
                context.textPosition = CGPoint(x: x + 5, y: y + 5)
                CTLineDraw(CTLineCreateWithAttributedString(label), context)
            }
            let data = NSMutableData()
            guard let image = context.makeImage(),
                  let target = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil)
            else { throw Failure.unavailable }
            CGImageDestinationAddImage(target, image, [kCGImageDestinationLossyCompressionQuality: 0.78] as CFDictionary)
            guard CGImageDestinationFinalize(target) else { throw Failure.unavailable }
            return data as Data
        }
    }
}
