#if ENABLE_EXPERIMENTAL_TERMINAL_RUNTIMES
import Foundation

enum TinyASRCommand {
    static let usage = "tinyasr <文件> [--lang auto|zh|en] [--start 秒] [--end 秒] [--json]\ntinyasr models | tinyasr download zh|en"

    static func run(_ payload: Data, workspace: URL, models: TinyASRModels = .shared) async throws -> String {
        guard let raw = String(data: payload, encoding: .utf8), raw.last == "\0" else { throw TinyASRError(usage) }
        var args = raw.dropLast().split(separator: "\0", omittingEmptySubsequences: false).map(String.init)[...]
        guard let cwd = args.popFirst(), let first = args.popFirst() else { throw TinyASRError(usage) }
        switch first {
        case "--help": return usage
        case "models":
            let installed = await models.installed()
            return TinyASRModels.languages.map { "\($0) " + (installed.contains($0) ? "已安装" : "未安装") }.joined(separator: "\n")
        case "download":
            guard args.count == 1, let language = args.first else { throw TinyASRError(usage) }
            try await models.activity.perform(language, models: models)
            return "\(language) 已安装"
        default: break
        }
        var start = 0.0, end: Double?
        var language = "auto"
        var json = false
        while let key = args.popFirst() {
            switch key {
            case "--lang":
                guard let value = args.popFirst(), ["auto", "zh", "en"].contains(value) else { throw TinyASRError(usage) }
                language = value
            case "--json": json = true
            case "--start", "--end":
                guard let raw = args.popFirst(), let value = Double(raw), value.isFinite, value >= 0 else { throw TinyASRError(usage) }
                if key == "--start" { start = value } else { end = value }
            default: throw TinyASRError(usage)
            }
        }
        let url = try resolve(first, cwd: cwd, workspace: workspace)
        let result = try await TinyASREngine.shared.transcribe(url, language: language, start: start, end: end, models: models)
        return json ? String(decoding: try JSONEncoder().encode(result), as: UTF8.self) : result.text
    }

    static func resolve(_ path: String, cwd: String, workspace: URL) throws -> URL {
        let guest = path.hasPrefix("/") ? path : cwd + "/" + path
        let invalid = TinyASRError("请指定 iSH 的 /workspace 内可读的音视频文件。")
        guard guest.hasPrefix("/workspace/"), !guest.split(separator: "/").contains("..") else { throw invalid }
        let root = workspace.resolvingSymlinksInPath().standardizedFileURL
        let url = root.appendingPathComponent(String(guest.dropFirst("/workspace/".count))).standardizedFileURL.resolvingSymlinksInPath()
        guard url.path.hasPrefix(root.path + "/"),
              (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { throw invalid }
        return url
    }
}
#endif
