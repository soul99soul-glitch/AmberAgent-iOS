#if ENABLE_EXPERIMENTAL_TERMINAL_RUNTIMES
import Foundation
import CryptoKit
import zlib
import Observation

struct TinyASRError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
    static let missing = Self("请在「运行环境 → 离线转写」下载语言包，或运行 tinyasr download zh / en。")
}

actor TinyASRModels {
    static let shared = TinyASRModels(directory: URL.applicationSupportDirectory.appending(path: "TinyASR"))
    static let languages = ["zh", "en"]
    // TelegramMessenger/TinyASR, pinned sizes and SHA-256 before and after decompression.
    struct File: Sendable {
        let name: String
        let gzipSize: Int
        let gzipDigest: String
        let size: Int
        let digest: String
        var source: URL {
            URL(string: "https://huggingface.co/TelegramMessenger/TinyASR/resolve/fd84d0d9d53869464859e521b7e783ddae89f056/models/\(name).gz")!
        }
    }
    static let common = [
        File(name: "silero_vad.onnx", gzipSize: 1936861, gzipDigest: "4f4fd094f7d05a852d037c5c190c91fd2c0b87047f4f788da63ad7322e7fbc13",
             size: 2204103, digest: "f6f4407b41e05e277e7f5cfd9b9ae957b1dfe763c6076a934734c0b448e09b31"),
        File(name: "tinylid.bin", gzipSize: 3877996, gzipDigest: "40237963d6012b31ac8a62a3efe887f0a1a1a07ed6dd99bf0b3e48b739029876",
             size: 4443098, digest: "fd4535843d26625a3267b5ca269e145007c62188da718672930bb409653e64bc"),
        File(name: "tinypar.tpar", gzipSize: 714826, gzipDigest: "cc84c450dd4e4fd84932e09f1e4154cced22ce2026a2e949d26ceeca072a4d50",
             size: 809036, digest: "0a1d94dd4580a67ba3a38946ff66681e2640bf02e411604410a12b6103896ac9")
    ]
    static let packs = [
        "zh": File(name: "zh.tzf", gzipSize: 37248428, gzipDigest: "533cd1ccf30fc6f4e0308dfa81f80f0323bacc51a927c1850a24e7a8e176bb59",
             size: 49852403, digest: "77e634e6b16298862169df056b9f279dc9d4fd13f982eccc4f690c86a35e1bdd"),
        "en": File(name: "en-ru-uk.tzf", gzipSize: 33400935, gzipDigest: "5215d4e6c90b9c119f1267862d83833ba5b6ea9c28c5df4ebefe4265e26f2f53",
             size: 38257705, digest: "78ab8bfdf294829dcc804ec9403283bb9ce4e69483ea59812c49ea5934b7ee69")
    ]
    let directory: URL
    nonisolated let activity = TinyASRModelActivity()

    init(directory: URL) { self.directory = directory }

    private func present(_ file: File) -> Bool {
        (try? directory.appending(path: file.name).resourceValues(forKeys: [.fileSizeKey]).fileSize) == file.size
    }

    func installed() -> [String] {
        guard Self.common.allSatisfy(present) else { return [] }
        return Self.languages.filter { present(Self.packs[$0]!) }
    }

    fileprivate func remove(_ language: String) throws {
        try Task.checkCancellation()
        guard let pack = Self.packs[language] else { throw TinyASRError("请选择 zh 或 en。") }
        try FileManager.default.removeItem(at: directory.appending(path: pack.name))
        if installed().isEmpty { try FileManager.default.removeItem(at: directory) }
    }

    fileprivate func install(_ language: String) async throws {
        try Task.checkCancellation()
        guard let pack = Self.packs[language] else { throw TinyASRError("请选择 zh 或 en。") }
        var folder = directory
        let manager = FileManager.default
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        var flags = URLResourceValues()
        flags.isExcludedFromBackup = true
        try folder.setResourceValues(flags)
        for url in try manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) where url.pathExtension == "part" {
            try manager.removeItem(at: url)
        }
        // Publish the language last. Never discard an existing installation on a failed download.
        defer { if installed().isEmpty { try? manager.removeItem(at: folder) } }
        for file in Self.common + [pack] where !present(file) {
            try Task.checkCancellation()
            let (gzip, response) = try await URLSession.shared.download(from: file.source)
            defer { try? manager.removeItem(at: gzip) }
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw TinyASRError("下载失败，请重试。") }
            try Self.unpack(gzip, file: file, into: folder)
        }
    }

    static func unpack(_ gzip: URL, file: File, into folder: URL) throws {
        let invalid = TinyASRError("语言包校验失败，请重新下载。")
        guard try gzip.resourceValues(forKeys: [.fileSizeKey]).fileSize == file.gzipSize else { throw invalid }
        let input = try FileHandle(forReadingFrom: gzip)
        defer { try? input.close() }
        var compressed = SHA256()
        while let data = try input.read(upToCount: 64 * 1024), !data.isEmpty {
            try Task.checkCancellation()
            compressed.update(data: data)
        }
        guard compressed.finalize().map({ String(format: "%02x", $0) }).joined() == file.gzipDigest else { throw invalid }
        guard let stream = gzopen(gzip.path, "rb") else { throw invalid }
        defer { gzclose(stream) }
        let temp = folder.appending(path: file.name + ".part")
        try Data().write(to: temp)
        defer { try? FileManager.default.removeItem(at: temp) }
        let output = try FileHandle(forWritingTo: temp)
        var closed = false
        defer { if !closed { try? output.close() } }
        var hash = SHA256()
        var total = 0
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            try Task.checkCancellation()
            let n = buffer.withUnsafeMutableBytes { gzread(stream, $0.baseAddress, UInt32($0.count)) }
            guard n >= 0, total + Int(n) <= file.size else { throw invalid }
            if n == 0 { break }
            total += Int(n)
            let chunk = Data(buffer.prefix(Int(n)))
            hash.update(data: chunk)
            try output.write(contentsOf: chunk)
        }
        try output.close()
        closed = true
        guard gzeof(stream) == 1, total == file.size, hash.finalize().map({ String(format: "%02x", $0) }).joined() == file.digest else { throw invalid }
        try Task.checkCancellation()
        guard rename(temp.path, folder.appending(path: file.name).path) == 0 else { throw TinyASRError("无法保存语言包。") }
    }
}

/// One operation per model directory, shared by the terminal and every settings presentation.
@MainActor @Observable
final class TinyASRModelActivity {
    private(set) var installed: [String]?
    private(set) var pending: String?
    private(set) var failure: String?
    @ObservationIgnored private var operation: Task<Void, Error>?

    nonisolated init() {}

    func refresh(_ models: TinyASRModels) async {
        installed = await models.installed()
    }

    func cancel() { operation?.cancel() }

    func perform(_ language: String, remove: Bool = false, models: TinyASRModels) async throws {
        try Task.checkCancellation()
        guard pending == nil else { throw TinyASRError("正在处理语言包，请稍候。") }
        pending = language
        failure = nil
        let task = Task {
            if remove { try await models.remove(language) }
            else { try await models.install(language) }
        }
        operation = task
        let result = await withTaskCancellationHandler { await task.result } onCancel: { task.cancel() }
        await refresh(models)
        operation = nil
        pending = nil
        if case .failure(let error) = result, !task.isCancelled { failure = error.localizedDescription }
        try result.get()
    }
}
#endif
