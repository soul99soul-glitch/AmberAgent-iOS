// SPDX-License-Identifier: GPL-3.0-or-later
import CTinyASR
import Foundation

enum Format: String { case text, timestamp, json }

struct Options {
    static let usage = """
    tinyasr models | status | download zh|en
    tinyasr [--lang auto|zh|en] [--format text|timestamp|json] [--no-para] FILE
    """
    var language: Language?
    var format = Format.text
    var paragraphs = true
    let file: URL

    init(_ args: [String]) throws {
        var input: String?
        var iterator = args.makeIterator()
        while let arg = iterator.next() {
            switch arg {
            case "--lang":
                guard let code = iterator.next(), code == "auto" || Language(rawValue: code) != nil else { throw Failure(Self.usage) }
                language = Language(rawValue: code)
            case "--format":
                guard let value = iterator.next().flatMap(Format.init(rawValue:)) else { throw Failure(Self.usage) }
                format = value
            case "--no-para": paragraphs = false
            default:
                guard input == nil, !arg.hasPrefix("-"), !arg.contains("://") else { throw Failure(Self.usage) }
                input = arg
            }
        }
        guard let input else { throw Failure(Self.usage) }
        file = URL(fileURLWithPath: input)
    }
}

@main enum CLI {
    static func main() async {
        let job = Task { try await run(Array(CommandLine.arguments.dropFirst())) }
        let signals = [SIGINT, SIGTERM].map { number in
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
            source.setEventHandler { @Sendable in job.cancel() }
            source.resume()
            return source
        }
        defer { for signal in signals { signal.cancel() } }
        do { try await job.value }
        catch {
            if job.isCancelled { exit(130) }
            FileHandle.standardError.write(Data("tinyasr: \(error)\n".utf8))
            exit(1)
        }
    }

    static func run(_ args: [String]) async throws {
        guard tinyasr_version() == 10 else { throw Failure("需要 TinyASR API 10") }
        let directory = ProcessInfo.processInfo.environment["TINYASR_MODEL_DIR"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Amber/TinyASR")
        let models = Models(folder: directory)
        switch args.first {
        case "status", "models":
            guard args.count == 1 else { throw Failure(Options.usage) }
            let ready = models.ready()
            if args.first == "status" {
                print(String(decoding: try JSONEncoder().encode(["installed": ready]), as: UTF8.self))
            } else {
                for language in Language.allCases {
                    print(language.rawValue, ready.contains(language) ? "已安装" : "未安装")
                }
                print(directory.path)
            }
        case "download":
            guard args.count == 2, let language = Language(rawValue: args[1]) else { throw Failure(Options.usage) }
            try await models.download(language)
            print("\(language.rawValue) 已安装")
        case "--help", "-h", nil: print(Options.usage)
        default:
            let options = try Options(args)
            let lines = try await models.transcribe(options.file, language: options.language, paragraphs: options.paragraphs)
            try Task.checkCancellation()
            switch options.format {
            case .json: print(String(decoding: try JSONEncoder().encode(lines), as: UTF8.self))
            case .timestamp: for line in lines { print(line.timestamped) }
            case .text: for line in lines { print(line.text) }
            }
        }
    }
}
