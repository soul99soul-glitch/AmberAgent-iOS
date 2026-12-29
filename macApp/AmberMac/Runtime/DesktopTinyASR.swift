import Foundation

/// Only the external CLI knows the model formats. Neither discovery nor recognition installs them.
struct DesktopTinyASR: Sendable {
    enum Language: String, CaseIterable, Decodable { case zh, en }

    let executable: URL
    let modelDirectory: URL

    static var local: Self? {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let directories = [home.appendingPathComponent(".local/bin").path, "/opt/homebrew/bin", "/usr/local/bin"]
        guard let executable = directories.map({ URL(fileURLWithPath: $0).appendingPathComponent("tinyasr") })
            .first(where: { FileManager.default.isExecutableFile(atPath: $0.path) }) else { return nil }
        return Self(executable: executable, modelDirectory: home.appendingPathComponent("Library/Application Support/Amber/TinyASR"))
    }

    func installed() async throws -> [Language] {
        struct Status: Decodable { let installed: [Language] }
        let data = try await run(["status"], timeout: 10)
        return try JSONDecoder().decode(Status.self, from: data).installed
    }

    func download(_ language: Language) async throws {
        _ = try await run(["download", language.rawValue], timeout: 600)
    }

    func transcribe(_ audio: URL) async throws -> String {
        guard audio.isFileURL else { throw DesktopVideoWatchService.Failure.unavailable }
        let data = try await run(["--lang", "auto", "--format", "timestamp", audio.path],
                                 timeout: DesktopVideoWatchService.timeout)
        guard let text = String(data: data, encoding: .utf8),
              text.split(separator: "\n").allSatisfy({ VideoReading.stamp($0) != nil }) else {
            throw DesktopVideoWatchService.Failure.unavailable
        }
        return text
    }

    private func run(_ arguments: [String], timeout: Double) async throws -> Data {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("amber-tinyasr-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: folder) }
        return try await DesktopVideoWatchService.Job.run(executable, arguments, in: folder,
                                                         timeout: timeout, modelDirectory: modelDirectory)
    }
}
