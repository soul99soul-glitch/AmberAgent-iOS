import AppKit
import AVFoundation
import CoreMedia
import Foundation
import ScreenCaptureKit

struct DesktopScreenRecordOutput: Equatable, Sendable {
    var videoPath: String
    var posterPath: String?
    var durationMs: Int
    var sizeBytes: Int64
}

enum DesktopScreenRecordError: LocalizedError, Equatable {
    case permissionDenied
    case displayUnavailable
    case recordingFailed(String)
    case exceedsSizeLimit

    var errorDescription: String? {
        switch self {
        case .permissionDenied:
            "未获得系统录屏权限，请在「系统设置 › 隐私与安全性 › 录屏与系统录音」允许 Amber 后重试"
        case .displayUnavailable:
            "Mac 主显示器暂不可用，无法录屏"
        case .recordingFailed(let msg):
            msg
        case .exceedsSizeLimit:
            "录屏文件超过 8 MB 限制，请缩短录屏时长后重试"
        }
    }
}

/// Injectable recording backend so unit tests can verify clamping, permission gating, and <= 8 MiB enforcement.
protocol DesktopScreenRecordingBackend: Sendable {
    func hasPermission() -> Bool
    func requestPermission() -> Bool
    func recordMainDisplay(seconds: Int, maxBytes: Int64) async throws -> DesktopScreenRecordOutput
}

/// F-lite macOS screen recorder: captures H.264 MP4 <= 8 MiB and extracts a JPEG first-frame poster.
final class DesktopScreenRecorder: @unchecked Sendable {
    static let maxBytes: Int64 = 8 * 1024 * 1024
    static let defaultSeconds = 10
    static let minSeconds = 1
    static let maxSeconds = 30

    private let backend: any DesktopScreenRecordingBackend

    init(backend: any DesktopScreenRecordingBackend = SystemDesktopScreenRecordingBackend()) {
        self.backend = backend
    }

    static func clampedSeconds(_ raw: Int?) -> Int {
        min(maxSeconds, max(minSeconds, raw ?? defaultSeconds))
    }

    /// Computes a conservative H.264 video bitrate (bps) so an N-second clip stays comfortably under 8 MiB.
    static func targetBitrate(forSeconds seconds: Int, maxBytes: Int64 = maxBytes) -> Int {
        let clamped = Double(clampedSeconds(seconds))
        // Budget 82% of maxBytes for video elementary stream (leaving room for MP4 container overhead).
        let budgetBits = Double(maxBytes) * 8.0 * 0.82
        let rawBps = Int(budgetBits / clamped)
        return max(350_000, min(2_800_000, rawBps))
    }

    func record(seconds rawSeconds: Int?, promptPermissionOnSpot: Bool) async throws -> DesktopScreenRecordOutput {
        let seconds = Self.clampedSeconds(rawSeconds)
        if !backend.hasPermission() {
            guard promptPermissionOnSpot, backend.requestPermission() else {
                throw DesktopScreenRecordError.permissionDenied
            }
        }
        let output = try await backend.recordMainDisplay(seconds: seconds, maxBytes: Self.maxBytes)
        guard output.sizeBytes > 0, output.sizeBytes <= Self.maxBytes else {
            throw DesktopScreenRecordError.exceedsSizeLimit
        }
        return output
    }
}

/// Production ScreenCaptureKit + AVAssetWriter H.264 MP4 recorder.
struct SystemDesktopScreenRecordingBackend: DesktopScreenRecordingBackend {
    func hasPermission() -> Bool {
        CGPreflightScreenCaptureAccess()
    }

    func requestPermission() -> Bool {
        CGRequestScreenCaptureAccess()
    }

    func recordMainDisplay(seconds: Int, maxBytes: Int64) async throws -> DesktopScreenRecordOutput {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first(where: { $0.displayID == CGMainDisplayID() }) else {
            throw DesktopScreenRecordError.displayUnavailable
        }

        let maxEdge: Double = 1280
        let scale = min(1.0, maxEdge / Double(max(display.width, display.height)))
        // H.264 requires even width/height.
        let width = max(2, (Int(Double(display.width) * scale) / 2) * 2)
        let height = max(2, (Int(Double(display.height) * scale) / 2) * 2)

        let baseDir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = baseDir
            .appendingPathComponent("AmberMacCrossDeviceMedia", isDirectory: true)
            .appendingPathComponent(UUID().uuidString.lowercased(), isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var keepRecording = false
        defer {
            if !keepRecording { try? FileManager.default.removeItem(at: dir) }
        }
        let videoURL = dir.appendingPathComponent("mac-screen-\(seconds)s.mp4")

        let bitrate = DesktopScreenRecorder.targetBitrate(forSeconds: seconds, maxBytes: maxBytes)
        let recordedMs = try await captureToMP4(
            display: display,
            width: width,
            height: height,
            seconds: seconds,
            bitrate: bitrate,
            outputURL: videoURL
        )

        var finalURL = videoURL
        var fileSize = Self.fileSize(of: finalURL)
        if fileSize > maxBytes {
            // Re-encode at lower preset or trim duration to strictly guarantee <= 8 MiB.
            let compressedURL = dir.appendingPathComponent("mac-screen-\(seconds)s-compact.mp4")
            if let shrunk = try? await reencodeUnderLimit(sourceURL: finalURL, destinationURL: compressedURL, maxBytes: maxBytes) {
                try? FileManager.default.removeItem(at: finalURL)
                finalURL = shrunk.url
                fileSize = shrunk.sizeBytes
            }
        }
        guard fileSize > 0, fileSize <= maxBytes else {
            throw DesktopScreenRecordError.exceedsSizeLimit
        }

        let posterURL = dir.appendingPathComponent("mac-screen-poster.jpg")
        let posterPath = await extractPosterJPEG(videoURL: finalURL, destinationURL: posterURL) ? posterURL.path : nil
        let actualDurationMs = await assetDurationMs(videoURL: finalURL) ?? recordedMs
        try Task.checkCancellation()
        keepRecording = true

        return DesktopScreenRecordOutput(
            videoPath: finalURL.path,
            posterPath: posterPath,
            durationMs: min(seconds * 1_000, max(1, actualDurationMs)),
            sizeBytes: fileSize
        )
    }

    private func captureToMP4(
        display: SCDisplay,
        width: Int,
        height: Int,
        seconds: Int,
        bitrate: Int,
        outputURL: URL
    ) async throws -> Int {
        let writer = try AVAssetWriter(outputURL: outputURL, fileType: .mp4)
        let videoSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: bitrate,
                AVVideoMaxKeyFrameIntervalKey: 30,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264MainAutoLevel,
            ],
        ]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        input.expectsMediaDataInRealTime = true
        guard writer.canAdd(input) else {
            throw DesktopScreenRecordError.recordingFailed("无法初始化视频编码器")
        }
        writer.add(input)

        let filter = SCContentFilter(display: display, excludingWindows: [])
        let config = SCStreamConfiguration()
        config.width = width
        config.height = height
        config.minimumFrameInterval = CMTime(value: 1, timescale: 15)
        config.queueDepth = 4
        config.pixelFormat = kCVPixelFormatType_32BGRA

        let sampleQueue = DispatchQueue(label: "app.amber.macos.screenRecorder.samples")
        let sink = StreamSampleSink(writer: writer, input: input)
        let stream = SCStream(filter: filter, configuration: config, delegate: nil)
        try stream.addStreamOutput(sink, type: .screen, sampleHandlerQueue: sampleQueue)

        let startedAt = Date()
        guard writer.startWriting() else {
            throw DesktopScreenRecordError.recordingFailed("无法开始写入录屏文件")
        }
        defer {
            if writer.status == .writing { writer.cancelWriting() }
        }
        try await stream.startCapture()
        do {
            try await Task.sleep(for: .seconds(seconds))
        } catch {
            try? await stream.stopCapture()
            throw error
        }
        try await stream.stopCapture()
        sink.finishAppending()
        await writer.finishWriting()
        guard writer.status == .completed else {
            throw DesktopScreenRecordError.recordingFailed("录屏封装失败，请重试")
        }
        return Int(Date().timeIntervalSince(startedAt) * 1_000)
    }

    private func reencodeUnderLimit(
        sourceURL: URL,
        destinationURL: URL,
        maxBytes: Int64
    ) async throws -> (url: URL, sizeBytes: Int64) {
        let asset = AVURLAsset(url: sourceURL)
        guard let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetMediumQuality) else {
            throw DesktopScreenRecordError.exceedsSizeLimit
        }
        session.outputURL = destinationURL
        session.outputFileType = .mp4
        session.shouldOptimizeForNetworkUse = true
        session.fileLengthLimit = maxBytes
        await session.export()
        guard session.status == .completed else {
            throw DesktopScreenRecordError.exceedsSizeLimit
        }
        let size = Self.fileSize(of: destinationURL)
        guard size > 0, size <= maxBytes else {
            throw DesktopScreenRecordError.exceedsSizeLimit
        }
        return (destinationURL, size)
    }

    private func extractPosterJPEG(videoURL: URL, destinationURL: URL) async -> Bool {
        let asset = AVURLAsset(url: videoURL)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 960, height: 960)
        do {
            let (cgImage, _) = try await generator.image(at: .zero)
            guard let jpeg = NSBitmapImageRep(cgImage: cgImage).representation(
                using: .jpeg,
                properties: [.compressionFactor: 0.72]
            ) else { return false }
            try jpeg.write(to: destinationURL, options: .atomic)
            return true
        } catch {
            return false
        }
    }

    private func assetDurationMs(videoURL: URL) async -> Int? {
        let asset = AVURLAsset(url: videoURL)
        guard let duration = try? await asset.load(.duration), duration.isNumeric else { return nil }
        let seconds = CMTimeGetSeconds(duration)
        guard seconds.isFinite, seconds > 0 else { return nil }
        return Int((seconds * 1_000).rounded())
    }

    private static func fileSize(of url: URL) -> Int64 {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let num = attrs[.size] as? NSNumber else { return 0 }
        return num.int64Value
    }
}

private final class StreamSampleSink: NSObject, SCStreamOutput, @unchecked Sendable {
    private let writer: AVAssetWriter
    private let input: AVAssetWriterInput
    private let lock = NSLock()
    private var sessionStarted = false
    private var finished = false

    init(writer: AVAssetWriter, input: AVAssetWriterInput) {
        self.writer = writer
        self.input = input
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, CMSampleBufferIsValid(sampleBuffer), CMSampleBufferDataIsReady(sampleBuffer) else { return }
        lock.withLock {
            guard !finished, writer.status == .writing else { return }
            let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
            guard pts.isValid else { return }
            if !sessionStarted {
                writer.startSession(atSourceTime: pts)
                sessionStarted = true
            }
            if input.isReadyForMoreMediaData {
                input.append(sampleBuffer)
            }
        }
    }

    func finishAppending() {
        lock.withLock {
            guard !finished else { return }
            finished = true
            input.markAsFinished()
        }
    }
}
