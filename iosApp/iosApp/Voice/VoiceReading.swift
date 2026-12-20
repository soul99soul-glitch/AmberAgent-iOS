import Foundation

struct VoiceReading {
    enum State { case idle, reading, pausedForChat, pausedManually, completed }
    enum Command { case resume, repeatChunk, skip, stop }

    private(set) var title = ""
    private(set) var chunks: [String] = []
    private(set) var currentIndex = 0
    private(set) var state = State.idle
    var current: String? { state == .reading ? chunks[currentIndex] : nil }
    var progress: String? {
        guard state != .idle else { return nil }
        let hint = state == .reading ? "随时插话可暂停" : state == .completed ? "已读完" : "已暂停"
        return "朗读《\(title)》\(currentIndex + 1)/\(chunks.count) · \(hint)"
    }

    mutating func start(title: String, chunks: [String]) {
        self = VoiceReading()
        guard !chunks.isEmpty else { return }
        self.title = title
        self.chunks = chunks
        state = .reading
    }

    mutating func pause(manually: Bool = false) {
        if state == .reading { state = manually ? .pausedManually : .pausedForChat }
    }

    mutating func jump(to index: Int) {
        guard chunks.indices.contains(index) else { return }
        currentIndex = index
        state = .reading
    }

    mutating func apply(_ command: Command) {
        guard !chunks.isEmpty else { return }
        switch command {
        case .stop: self = VoiceReading()
        case .resume: jump(to: state == .completed ? 0 : currentIndex)
        case .repeatChunk: state = .reading
        case .skip:
            if currentIndex + 1 == chunks.count { state = .completed }
            else { currentIndex += 1; state = .reading }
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

    struct Source: Sendable {
        let name: String
        let preview: String
        let path: String?
        var isText: Bool { Self.supports(name) }
        static func supports(_ name: String) -> Bool {
            ["md", "markdown", "txt"].contains((name as NSString).pathExtension.lowercased())
        }

        func load() -> [String] {
            var text = preview
            // Only reopen the document picker's preserved copy, never an arbitrary path from chat.
            if isText, let path, let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
                let stored = URL(fileURLWithPath: path)
                let folder = stored.deletingLastPathComponent().lastPathComponent
                let root = base.appendingPathComponent("AmberSelectedAttachments").resolvingSymlinksInPath()
                let file = root.appendingPathComponent(folder).appendingPathComponent(name).resolvingSymlinksInPath()
                if UUID(uuidString: folder) != nil, stored.lastPathComponent == name,
                   file.deletingLastPathComponent().deletingLastPathComponent().path == root.path,
                   let data = try? Data(contentsOf: file, options: .mappedIfSafe),
                   let full = DocumentAccessStore.decodeText(data) { text = full }
            }
            return VoiceReading.split(text, forLyrics: true)
        }

        static func attachment(in text: String) -> Source? {
            guard let header = text.range(of: "[文件上下文]\n来源文件："),
                  let body = text.range(of: "\n内容：\n", range: header.upperBound..<text.endIndex),
                  let end = text.range(of: "\n[/文件上下文]", options: .backwards), body.upperBound <= end.lowerBound else { return nil }
            let fields = text[header.upperBound..<body.lowerBound].components(separatedBy: "\n")
            let path = fields.first { $0.hasPrefix("原始文件路径：") }.map { String($0.dropFirst("原始文件路径：".count)) }
            let source = Source(name: fields[0], preview: String(text[body.upperBound..<end.lowerBound]), path: path)
            return source.isText ? source : nil
        }
    }

    static func split(_ markdown: String, forLyrics: Bool = false) -> [String] {
        // Keep paragraphs separately selectable. Long sentences stay intact for natural speech.
        let maximum = forLyrics ? 64 : 600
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
            if chunk.count + sentence.count > maximum { flush() }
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
            if forLyrics || chunk.count >= 400 { flush() }
        }
        flush()
        return chunks
    }
}
