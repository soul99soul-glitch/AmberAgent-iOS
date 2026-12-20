import Foundation

/// State machine, Markdown cleanup, sentence-aware 400–600 char chunking, Chinese reading commands,
/// and security-bounded preserved attachment reloader for macOS voice call `.md` / `.markdown` / `.txt` reading.
struct DesktopVoiceReading: Equatable, Sendable {
    enum State: Equatable, Sendable { case idle, reading, pausedForChat, completed }
    enum Command: Equatable, Sendable { case resume, repeatChunk, skip, stop }

    private(set) var title = ""
    private(set) var chunks: [String] = []
    private(set) var currentIndex = 0
    private(set) var state = State.idle

    var current: String? {
        guard state == .reading, chunks.indices.contains(currentIndex) else { return nil }
        return chunks[currentIndex]
    }

    var progress: String? {
        guard state != .idle, !chunks.isEmpty else { return nil }
        let hint = state == .reading ? "随时插话可暂停" : state == .completed ? "已读完" : "已暂停"
        return "朗读《\(title)》\(currentIndex + 1)/\(chunks.count) · \(hint)"
    }

    mutating func start(title: String, chunks: [String]) {
        self = DesktopVoiceReading()
        guard !chunks.isEmpty else { return }
        self.title = title
        self.chunks = chunks
        state = .reading
    }

    mutating func pause() {
        if state == .reading { state = .pausedForChat }
    }

    mutating func apply(_ command: Command) {
        guard !chunks.isEmpty else { return }
        switch command {
        case .stop:
            self = DesktopVoiceReading()
        case .resume, .repeatChunk:
            state = .reading
        case .skip:
            if currentIndex + 1 >= chunks.count {
                state = .completed
            } else {
                currentIndex += 1
                state = .reading
            }
        }
    }

    static func command(_ text: String) -> Command? {
        switch text.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters)) {
        case "继续念", "继续读", "接着念", "接着读", "继续朗读": .resume
        case "重念这段", "重读这段", "再念一遍", "再读一遍": .repeatChunk
        case "下一段", "跳过", "跳过这段": .skip
        case "停止朗读", "别念了", "别读了", "停止阅读": .stop
        default: nil
        }
    }

    struct Source: Equatable, Sendable {
        let name: String
        let preview: String
        let path: String?

        var isText: Bool {
            ["md", "markdown", "txt"].contains((name as NSString).pathExtension.lowercased())
        }

        /// Security boundary: full-file reload ONLY reads from the app's own preserved attachment
        /// storage directory (`<allowedRoot>/<uuid>/<sanitizedName>`), validated via canonical
        /// symlink-resolved paths. NEVER opens arbitrary paths parsed from chat text.
        func load(allowedRoot: URL = DesktopDocumentImport.attachmentDirectory) -> [String] {
            var text = preview
            if isText, let path, !path.isEmpty {
                let stored = URL(fileURLWithPath: path)
                let folder = stored.deletingLastPathComponent().lastPathComponent
                let sanitizedName = stored.lastPathComponent
                let expectedName = name
                    .split(whereSeparator: { $0 == "/" || $0 == "\\" })
                    .last
                    .map(String.init) ?? name
                let root = allowedRoot.resolvingSymlinksInPath()
                let file = root
                    .appendingPathComponent(folder, isDirectory: true)
                    .appendingPathComponent(sanitizedName)
                    .resolvingSymlinksInPath()
                if UUID(uuidString: folder) != nil,
                   sanitizedName == expectedName,
                   !sanitizedName.isEmpty,
                   sanitizedName != ".",
                   sanitizedName != "..",
                   file.deletingLastPathComponent().deletingLastPathComponent().path == root.path,
                   let data = try? Data(contentsOf: file, options: .mappedIfSafe),
                   let full = Self.decodeText(data) {
                    text = full
                }
            }
            return DesktopVoiceReading.split(text)
        }

        static func attachment(in text: String) -> Source? {
            // 1. iOS / cross-platform [文件上下文] block
            if let header = text.range(of: "[文件上下文]\n来源文件："),
               let body = text.range(of: "\n内容：\n", range: header.upperBound..<text.endIndex),
               let end = text.range(of: "\n[/文件上下文]", options: .backwards),
               body.upperBound <= end.lowerBound {
                let fields = text[header.upperBound..<body.lowerBound].components(separatedBy: "\n")
                if let firstName = fields.first, !firstName.isEmpty {
                    let path = fields.first { $0.hasPrefix("原始文件路径：") }
                        .map { String($0.dropFirst("原始文件路径：".count)) }
                    let source = Source(name: firstName, preview: String(text[body.upperBound..<end.lowerBound]), path: path)
                    if source.isText { return source }
                }
            }
            // 2. macOS DesktopMessageAttachment.kind == .text block:
            //    --- <name> ---\n([原始文件：<path> (<mime>)]\n)?<body>\n---
            if let regex = try? NSRegularExpression(pattern: #"(?ms)^--- ([^\n]+?) ---\n(?:\[原始文件：([^\n]+?) \([^)\n]+\)\]\n)?([\s\S]*?)\n---$"#) {
                let nsText = text as NSString
                let matches = regex.matches(in: text, range: NSRange(location: 0, length: nsText.length))
                for match in matches.reversed() {
                    let name = nsText.substring(with: match.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
                    let pathRange = match.range(at: 2)
                    let path = pathRange.location != NSNotFound ? nsText.substring(with: pathRange) : nil
                    let preview = nsText.substring(with: match.range(at: 3))
                    let source = Source(name: name, preview: preview, path: path)
                    if source.isText { return source }
                }
            }
            return nil
        }

        static func attachment(in message: DesktopMessage) -> Source? {
            if let found = attachment(in: message.text) {
                return found
            }
            for part in message.parts.reversed() where part.kind == .text {
                if let text = part.text, let found = attachment(in: text) {
                    return found
                }
            }
            return nil
        }

        private static func decodeText(_ data: Data) -> String? {
            if let utf8 = String(data: data, encoding: .utf8) { return utf8 }
            if let utf16 = String(data: data, encoding: .utf16) { return utf16 }
            let gb18030 = String.Encoding(
                rawValue: CFStringConvertEncodingToNSStringEncoding(
                    CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)
                )
            )
            return String(data: data, encoding: gb18030)
        }
    }

    static func split(_ markdown: String) -> [String] {
        var text = markdown.replacingOccurrences(of: "\r\n", with: "\n")
        for (pattern, replacement) in [
            (#"(?m)^[ \t]*(?:[-*_][ \t]*){3,}$"#, ""),
            (#"(?m)^[ \t]*(?:>[ \t]*)*(?:#{1,6}[ \t]+)?(?:(?:[-*+])[ \t]+)?"#, ""),
            (#"!?\[([^\]]*)\]\([^)]+\)"#, "$1"),
            (#"[\x60*_]+"#, "")
        ] {
            text = text.replacingOccurrences(of: pattern, with: replacement, options: .regularExpression)
        }
        var chunks: [String] = []
        var chunk = ""
        func flush() {
            let value = chunk.trimmingCharacters(in: .whitespacesAndNewlines)
            if !value.isEmpty { chunks.append(value) }
            chunk = ""
        }
        func add(_ sentence: String) {
            if chunk.count + sentence.count > 600 { flush() }
            chunk += sentence
        }
        for line in text.split(separator: "\n") {
            let paragraph = line.trimmingCharacters(in: .whitespaces)
            guard !paragraph.isEmpty else { continue }
            if !chunk.isEmpty { chunk += "\n\n" }
            var sentence = ""
            for char in paragraph {
                if let last = sentence.last, "。！？!?；;…".contains(last) || (last == "." && char.isWhitespace),
                   !"。！？!?…」』”’）".contains(char) {
                    add(sentence)
                    sentence = ""
                }
                sentence.append(char)
            }
            add(sentence)
            if chunk.count >= 400 { flush() }
        }
        flush()
        return chunks
    }
}
