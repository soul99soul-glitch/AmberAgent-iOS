// SPDX-License-Identifier: GPL-3.0-or-later
import CTinyASR
import CryptoKit
import Foundation

struct Failure: Error, CustomStringConvertible {
    let description: String
    init(_ message: String) { description = message }
}

enum Language: String, CaseIterable, Codable {
    case zh, en
    var model: Model { self == .zh ? .chinese : .english }
}

struct Model {
    let name: String
    let compressedSHA: String
    let sha: String
    static let revision = "fd84d0d9d53869464859e521b7e783ddae89f056"
    static let vad = Model(name: "silero_vad.onnx",
        compressedSHA: "4f4fd094f7d05a852d037c5c190c91fd2c0b87047f4f788da63ad7322e7fbc13",
        sha: "f6f4407b41e05e277e7f5cfd9b9ae957b1dfe763c6076a934734c0b448e09b31")
    static let lid = Model(name: "tinylid.bin",
        compressedSHA: "40237963d6012b31ac8a62a3efe887f0a1a1a07ed6dd99bf0b3e48b739029876",
        sha: "fd4535843d26625a3267b5ca269e145007c62188da718672930bb409653e64bc")
    static let paragraph = Model(name: "tinypar.tpar",
        compressedSHA: "cc84c450dd4e4fd84932e09f1e4154cced22ce2026a2e949d26ceeca072a4d50",
        sha: "0a1d94dd4580a67ba3a38946ff66681e2640bf02e411604410a12b6103896ac9")
    static let chinese = Model(name: "zh.tzf",
        compressedSHA: "533cd1ccf30fc6f4e0308dfa81f80f0323bacc51a927c1850a24e7a8e176bb59",
        sha: "77e634e6b16298862169df056b9f279dc9d4fd13f982eccc4f690c86a35e1bdd")
    static let english = Model(name: "en-ru-uk.tzf",
        compressedSHA: "5215d4e6c90b9c119f1267862d83833ba5b6ea9c28c5df4ebefe4265e26f2f53",
        sha: "78ab8bfdf294829dcc804ec9403283bb9ce4e69483ea59812c49ea5934b7ee69")

    private func matches(_ file: URL, digest: String) -> Bool {
        guard let bytes = try? Data(contentsOf: file, options: .mappedIfSafe) else { return false }
        return SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined() == digest
    }

    func installed(in folder: URL) -> Bool {
        matches(folder.appendingPathComponent(name), digest: sha)
    }

    func install(_ archive: URL, in folder: URL) throws {
        guard matches(archive, digest: compressedSHA), let input = gzopen(archive.path, "rb") else {
            throw Failure("模型下载校验失败 \(name)")
        }
        defer { gzclose(input) }
        let temp = folder.appendingPathComponent(".\(UUID()).part")
        defer { try? FileManager.default.removeItem(at: temp) }
        guard let output = fopen(temp.path, "wx") else { throw Failure("无法创建临时模型") }
        do {
            defer { fclose(output) }
            var buffer = [UInt8](repeating: 0, count: 64 * 1024)
            while true {
                try Task.checkCancellation()
                let n = gzread(input, &buffer, UInt32(buffer.count))
                if n == 0 { break }
                guard n > 0, fwrite(buffer, 1, Int(n), output) == Int(n) else { throw Failure("解压失败 \(name)") }
            }
        }
        try Task.checkCancellation()
        guard matches(temp, digest: sha), rename(temp.path, folder.appendingPathComponent(name).path) == 0 else {
            throw Failure("模型校验或安装失败 \(name)")
        }
    }

    func download(in folder: URL) async throws {
        if installed(in: folder) { return }
        let base = "https://huggingface.co/TelegramMessenger/TinyASR/resolve/\(Self.revision)/models/"
        let url = URL(string: base + name + ".gz")!
        let (file, response) = try await URLSession.shared.download(from: url)
        defer { try? FileManager.default.removeItem(at: file) }
        guard (response as? HTTPURLResponse)?.statusCode == 200, response.url?.scheme == "https" else {
            throw Failure("无法下载 \(name)")
        }
        try install(file, in: folder)
    }
}

struct Models {
    let folder: URL

    func ready() -> [Language] {
        guard Model.vad.installed(in: folder), Model.lid.installed(in: folder) else { return [] }
        return Language.allCases.filter { $0.model.installed(in: folder) }
    }

    func download(_ language: Language) async throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for model in [Model.vad, .lid, .paragraph, language.model] {
            try Task.checkCancellation()
            try await model.download(in: folder)
        }
    }
}
