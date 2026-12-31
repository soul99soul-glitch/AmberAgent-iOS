#if os(iOS)
import AVFoundation
import CryptoKit
import Foundation

struct VoiceLockError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

struct VoiceLockFiles: Sendable {
    static let local = Self(root: URL.applicationSupportDirectory.appending(path: "VoiceLock"))
    struct Model: Sendable {
        let name: String
        let bytes: Int
        let sha256: String
        var url: URL {
            URL(string: "https://github.com/arbazsiddiqui/voxlock/releases/download/sherpa-onnx-models-v2/\(name)")!
        }
    }
    static let models = [
        Model(name: "voxlock_enroll.onnx", bytes: 21_024_406,
              sha256: "850ed19ec52ff80421e4746b0028647f36ffba4997ab776b5180c49bd948f41e"),
        Model(name: "voxlock_chunk_int8.onnx", bytes: 56_561_266,
              sha256: "2d1716a0df324188ec43e134ec72ba22d8ae13a7f2ce3a976a81113db844a65a")
    ]
    struct Status: Equatable, Sendable {
        var model = false
        var sample = false
        var ready: Bool { model && sample }
        var action: String { model ? "录制 5 秒声纹" : "下载模型 77.6 MB" }
    }
    let root: URL
    private let assets: [Model]
    init(root: URL, assets: [Model] = Self.models) {
        self.root = root
        self.assets = assets
    }
    var directory: URL { root.appending(path: "sherpa-v2-int8") }
    var sample: URL { root.appending(path: "owner.wav") }

    func prepare() throws {
        var folder = root
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var flags = URLResourceValues()
        flags.isExcludedFromBackup = true
        try folder.setResourceValues(flags)
    }

    func status() async -> Status {
        let model = assets.allSatisfy { file in
            (try? Self.verify(directory.appending(path: file.name), model: file)) != nil
        }
        return Status(model: model, sample: (try? Self.readSample(sample)) != nil)
    }

    static func verify(_ url: URL, model: Model) throws {
        let invalid = VoiceLockError("声纹模型校验失败，请重新下载。")
        guard try url.resourceValues(forKeys: [.fileSizeKey]).fileSize == model.bytes else { throw invalid }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var hash = SHA256()
        while let block = try file.read(upToCount: 256 * 1024), !block.isEmpty {
            try Task.checkCancellation()
            hash.update(data: block)
        }
        guard hash.finalize().map({ String(format: "%02x", $0) }).joined() == model.sha256 else { throw invalid }
    }

    typealias Progress = @Sendable (Double) -> Void
    typealias Fetch = @Sendable (Model, @escaping Progress) async throws -> URL

    // The settings activity serializes mutations. Publish the pair in a single directory swap.
    func install(progress: @escaping Progress, fetch: Fetch = Self.download) async throws {
        try prepare()
        let fm = FileManager.default
        let stage = root.appending(path: "models.part")
        if fm.fileExists(atPath: stage.path) { try fm.removeItem(at: stage) }
        try fm.createDirectory(at: stage, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: stage) }
        let total = Double(assets.reduce(0) { $0 + $1.bytes })
        var done = 0
        for model in assets {
            try Task.checkCancellation()
            let temp = try await fetch(model) { [done] fraction in
                progress((Double(done) + Double(model.bytes) * fraction) / total)
            }
            defer { try? fm.removeItem(at: temp) }
            try Self.verify(temp, model: model)
            try fm.moveItem(at: temp, to: stage.appending(path: model.name))
            done += model.bytes
            progress(Double(done) / total)
        }
        try Task.checkCancellation()
        if fm.fileExists(atPath: directory.path) {
            _ = try fm.replaceItemAt(directory, withItemAt: stage)
        } else {
            try fm.moveItem(at: stage, to: directory)
        }
    }

    // Async downloads use a completion handler, which suppresses didWriteData.
    // Each delegate owns one task and its observation for the duration of the download.
    private final class Transfer: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        let progress: Progress
        let size: Int
        private var observation: NSKeyValueObservation?
        init(size: Int, progress: @escaping Progress) { self.size = size; self.progress = progress }

        func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
            observation = task.observe(\.countOfBytesReceived, options: [.new]) { [size, progress] task, _ in
                progress(min(1, Double(task.countOfBytesReceived) / Double(size)))
            }
        }
    }

    static func download(_ model: Model, progress: @escaping Progress) async throws -> URL {
        let delegate = Transfer(size: model.bytes, progress: progress)
        let session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let (temp, response) = try await session.download(from: model.url)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            try? FileManager.default.removeItem(at: temp)
            throw VoiceLockError("下载失败，请检查网络后重试。")
        }
        return temp
    }

    enum Resource { case model, sample }

    func remove(_ item: Resource) async throws {
        try FileManager.default.removeItem(at: item == .model ? directory : sample)
    }

    static func readSample(_ url: URL) throws -> [Float] {
        let file = try AVAudioFile(forReading: url)
        let format = file.processingFormat
        guard format.sampleRate == 16_000, format.channelCount == 1,
              (48_000...81_600).contains(file.length),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(file.length))
        else { throw VoiceLockError("样音需至少 3 秒，请重新录制。") }
        try file.read(into: buffer)
        guard let channel = buffer.floatChannelData?[0], buffer.frameLength >= 48_000 else {
            throw VoiceLockError("未能读取声纹样音。")
        }
        let samples = Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
        try validate(samples)
        return samples
    }

    static func validate(_ samples: [Float]) throws {
        guard samples.count >= 48_000 else { throw VoiceLockError("样音需至少 3 秒，请重新录制。") }
        // Require one second of audible 20 ms windows, not a single click in an otherwise silent clip.
        let voiced = stride(from: 0, through: samples.count - 320, by: 320).filter { start in
            samples[start..<(start + 320)].reduce(Float.zero) { $0 + $1 * $1 } >= 320 * 0.005 * 0.005
        }
        guard voiced.count >= 50, samples.allSatisfy(\.isFinite) else {
            throw VoiceLockError("声音太轻，请靠近麦克风连续说话。")
        }
    }
}
#endif
