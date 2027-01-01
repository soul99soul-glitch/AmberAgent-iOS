import CryptoKit
import Foundation

/// Shared by the two native watch_video hosts. Only the executing host owns source material.
enum VideoReading {
    struct Anchor: Codable, Sendable, Equatable {
        let anchor: String
        let text: String
    }

    struct Highlight: Codable, Sendable {
        let time: String
        let text: String
    }

    enum Focus: Equatable, Sendable {
        case overview, time(Int, Int?), chapter(Int), invalid

        static func parse(_ anchor: String?, start: Int?, end: Int?) -> Self {
            if let anchor {
                guard start == nil, end == nil else { return .invalid }
                if anchor.hasPrefix("chapter:"), let number = decimal(anchor.dropFirst(8)), number > 0 {
                    return .chapter(number)
                }
                guard anchor.hasPrefix("time:") else { return .invalid }
                let parts = anchor.dropFirst(5).split(separator: "-", omittingEmptySubsequences: false)
                guard parts.count == 2, let from = decimal(parts[0]), let to = decimal(parts[1]) else { return .invalid }
                return parse(nil, start: from, end: to)
            }
            guard start != nil || end != nil else { return .overview }
            guard (0...31_536_000).contains(start ?? 0),
                  end.map({ $0 > (start ?? 0) && $0 <= 31_536_000 }) ?? true else { return .invalid }
            return .time(start ?? max(0, (end ?? 60) - 60), end)
        }

        private static func decimal(_ value: Substring) -> Int? {
            value.utf8.allSatisfy { (48...57).contains($0) } ? Int(value) : nil
        }

        func resolved(_ chapters: [Anchor], duration: Int?) -> Self {
            switch self {
            case .chapter(let number):
                guard number > 0, number <= chapters.count else { return .invalid }
                let focus = Self.parse(chapters[number - 1].anchor, start: nil, end: nil)
                guard case .time = focus else { return .invalid }
                return focus.resolved([], duration: duration)
            case let .time(start, end):
                if let duration, start >= duration { return .invalid }
                return .time(start, end)
            default: return self
            }
        }

        func extraction(duration: Int?) -> Range<Int>? {
            guard case let .time(start, end) = self else { return nil }
            let until = min(start + 60, end ?? Int.max, duration ?? Int.max)
            return until > start ? start..<until : nil
        }

        func limitation(duration: Int?) -> String? {
            guard case let .time(_, end) = self, let range = extraction(duration: duration) else { return nil }
            if min(end ?? Int.max, duration ?? Int.max) > range.upperBound {
                return "本次媒体只提取 \(range.lowerBound)–\(range.upperBound) 秒，可从 \(range.upperBound) 秒继续。"
            }
            if let end, let duration, end > duration { return "媒体在 \(duration) 秒结束，后续区间不可用。" }
            return nil
        }
    }

    static func validRef(_ value: String?) -> String? {
        guard let value, let id = UUID(uuidString: value), id.uuid.6 >> 4 == 4, id.uuid.8 >> 6 == 2 else { return nil }
        return value
    }

    static func sensitive(_ text: String) -> Bool {
        containsCredential(text, additionalPattern: nil)
    }

    private static let credentialPattern: NSRegularExpression = {
        let keys = #"(?:sessdata|bili[_-]?jct|dedeuserid|access[_-]?token|authorization|(?:set-)?cookie|sig|session[_-]?id|xsec[_-]?token|auth[_-]?key)"#
        let pattern = #"(?i)(?<![a-z0-9_])\#(keys)["']?\s*[:=]|[?&#;]\#(keys)(?=[&#;]|$)"#
        return try! NSRegularExpression(pattern: pattern)
    }()

    static func containsCredential(_ value: String, additionalPattern: NSRegularExpression?) -> Bool {
        var text = value
        for round in 0...2 {
            let range = NSRange(text.startIndex..., in: text)
            if credentialPattern.firstMatch(in: text, range: range) != nil ||
                additionalPattern?.firstMatch(in: text, range: range) != nil { return true }
            guard round < 2, text.contains("%") else { break }
            let escaped = text.replacingOccurrences(of: #"%(?![0-9a-fA-F]{2})"#, with: "%25", options: .regularExpression)
            guard let decoded = escaped.removingPercentEncoding else { return true }
            if decoded == text { break }
            text = decoded
        }
        return false
    }

    static func clip(_ text: String, _ bytes: Int) -> String {
        var prefix = text.utf8.prefix(bytes)
        while prefix.endIndex < text.utf8.endIndex && text.utf8[prefix.endIndex] & 0xc0 == 0x80 {
            prefix = prefix.dropLast()
        }
        return String(decoding: prefix, as: UTF8.self)
    }

    static func seconds(_ timestamp: Substring) -> Int? {
        let fields = timestamp.split(separator: ":", omittingEmptySubsequences: false)
        guard (2...3).contains(fields.count) else { return nil }
        var value = 0
        for (index, field) in fields.enumerated() {
            guard let n = Int(field), (0...525_600).contains(n), index == 0 || n < 60 else { return nil }
            value = value * 60 + n
        }
        return value <= 31_536_000 ? value : nil
    }

    static func stamp(_ line: Substring) -> Int? {
        guard line.first == "[", let close = line.prefix(14).firstIndex(of: "]") else { return nil }
        return seconds(line[line.index(after: line.startIndex)..<close])
    }

    static func select(_ text: String, focus: Focus, question: String?) -> String {
        guard !text.isEmpty, focus != .invalid else { return "" }
        var lines = text.split(whereSeparator: \.isNewline)
        if case let .time(start, end) = focus {
            lines = lines.filter { line in
                guard let time = stamp(line) else { return false }
                return time >= start && time < (end ?? Int.max)
            }
        }
        guard !lines.isEmpty else { return "" }
        let query = String((question ?? "").prefix(128)).lowercased()
        let terms = query.split { !$0.isLetter && !$0.isNumber }.filter { $0.count > 1 }
        if !terms.isEmpty {
            let keys = Set(terms.flatMap { term -> [String] in
                guard term.count > 2, term.contains(where: { !$0.isASCII }) else { return [String(term)] }
                return zip(term, term.dropFirst()).map { String([$0, $1]) }
            })
            var best = 0, hit = 0
            for (index, line) in lines.enumerated() {
                let lower = line.lowercased()
                let score = keys.reduce(0) { $0 + (lower.contains($1) ? 1 : 0) }
                if score > best { best = score; hit = index }
            }
            if best > 0 {
                let line = lines[hit]
                if line.utf8.count > 4096, let key = terms.max(by: { $0.count < $1.count }),
                   let match = line.range(of: String(key), options: .caseInsensitive) {
                    let from = line.index(match.lowerBound, offsetBy: -180, limitedBy: line.startIndex) ?? line.startIndex
                    let prefix = stamp(line) == nil || from == line.startIndex ? "" : String(line.prefix(while: { $0 != "]" })) + "] …"
                    return prefix + String(line[from...])
                }
                let before = hit > 0 && lines[hit - 1].utf8.count < 1024 ? hit - 1 : hit
                return lines[before..<min(lines.count, hit + 12)].joined(separator: "\n")
            }
        }
        if focus == .overview, text.utf8.count > 7000, lines.count > 12 {
            return [0, lines.count / 2, lines.count - 4].map {
                clip(lines[$0..<($0 + 4)].joined(separator: "\n"), 1600)
            }.joined(separator: "\n…\n")
        }
        return lines.joined(separator: "\n")
    }

    static func outline(_ text: String, highlights: [Highlight], duration: Int?) -> [Anchor] {
        var items = highlights.compactMap { item -> (Int, String)? in
            seconds(item.time[...]).map { ($0, item.text) }
        }
        let fromCaptions = items.isEmpty
        if fromCaptions {
            for line in text.split(whereSeparator: \.isNewline) {
                guard let second = stamp(line), second >= (items.last?.0 ?? -60) + 60 else { continue }
                items.append((second, String(line.drop(while: { $0 != "]" }).dropFirst().prefix(80))))
            }
        }
        return items.enumerated().compactMap { index, item in
            let boundary = index + 1 < items.count ? items[index + 1].0 : duration ?? (item.0 + 60)
            let end = fromCaptions ? min(boundary, item.0 + 60) : boundary
            guard end > item.0 else { return nil }
            return Anchor(anchor: "time:\(item.0)-\(end)", text: clip(item.1, 160))
        }
    }

    struct Report: Codable, Sendable {
        var ok = false
        var source: String
        var executor: String
        var title: String?
        var author: String?
        var duration_seconds: Double?
        var transcript_excerpt: String?
        var visual_notes: String?
        var highlights: [Highlight]? = []
        var asr_source: VideoASR.Source?
        var evidence: [String] = []
        var limitations: [String] = []
        var outline: [Anchor]?
        var excerpt: String?
        var source_ref: String?

        var containsCredentials: Bool {
            let fields = [source, executor, title, author, transcript_excerpt, visual_notes, excerpt, source_ref].compactMap { $0 }
            return fields.contains(where: sensitive) || evidence.contains(where: sensitive)
                || limitations.contains(where: sensitive)
                || highlights?.contains { sensitive($0.time) || sensitive($0.text) } == true
                || outline?.contains { sensitive($0.anchor) || sensitive($0.text) } == true
        }

        var duration: Int? { duration_seconds.flatMap { Int(exactly: $0.rounded(.up)) } }

        mutating func complete() {
            if outline == nil {
                outline = VideoReading.outline(transcript_excerpt ?? "", highlights: highlights ?? [], duration: duration)
            }
            if excerpt == nil {
                excerpt = [transcript_excerpt, visual_notes].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n")
            }
            var seen = Set<String>()
            evidence = evidence.filter { seen.insert($0).inserted }
            if !ok && limitations.isEmpty { limitations.append("未获得足够的音视频材料。") }
        }

        func encoded(focused: Bool) throws -> Data {
            var copy = self
            copy.complete()
            guard !copy.containsCredentials else { throw ReadingError.unsafe }
            let encoder = JSONEncoder()
            let limit = focused ? 49_152 : 10_240
            let original = copy.excerpt ?? ""
            copy.title = title.map { clip($0, 512) }
            copy.author = author.map { clip($0, 256) }
            copy.highlights = (highlights ?? []).prefix(12).map { Highlight(time: clip($0.time, 32), text: clip($0.text, 160)) }
            let outlineCount = copy.outline?.count ?? 0
            copy.outline = Array((copy.outline ?? []).prefix(12))
            copy.transcript_excerpt = transcript_excerpt.map { clip($0, 1024) }
            copy.visual_notes = visual_notes.map { clip($0, 2400) }
            copy.excerpt = clip(original, limit)
            let first = try encoder.encode(copy)
            if first.count <= limit {
                if original != copy.excerpt || copy.visual_notes != visual_notes ||
                    (highlights?.count ?? 0) > 12 || outlineCount > 12 {
                    copy.limitations.append("内容较长，已节选。")
                    let noted = try encoder.encode(copy)
                    if noted.count <= limit { return noted }
                }
                return first
            }
            copy.limitations = limitations.prefix(8).map { clip($0, 320) } + ["内容较长，已节选。"]
            copy.highlights = Array((copy.highlights ?? []).prefix(2))
            copy.outline = Array((copy.outline ?? []).prefix(4))
            copy.transcript_excerpt = transcript_excerpt.map { clip($0, 384) }
            copy.visual_notes = visual_notes.map { clip($0, 768) }
            let text = Array((copy.excerpt ?? "").prefix(limit))
            var low = 0, high = text.count
            while low < high {
                let mid = (low + high + 1) / 2
                copy.excerpt = String(text.prefix(mid))
                if try encoder.encode(copy).count <= limit { low = mid } else { high = mid - 1 }
            }
            copy.excerpt = String(text.prefix(low))
            let data = try encoder.encode(copy)
            guard data.count <= limit else { throw ReadingError.tooLarge }
            return data
        }

        func json(focused: Bool = false) -> String {
            guard let data = try? encoded(focused: focused) else {
                return #"{"ok":false,"outline":[],"excerpt":"","evidence":[],"limitations":["材料含敏感信息或超出读取限制。"]}"#
            }
            return String(decoding: data, as: UTF8.self)
        }
    }

    enum ReadingError: Error { case unsafe, tooLarge }

    struct Scope: Equatable, Sendable {
        let device: String
        let conversation: String
        let source: Data

        init?(device: String?, conversation: String?, source: [String]) {
            guard let device, !device.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  let conversation, !conversation.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !source.isEmpty else { return nil }
            self.device = device
            self.conversation = conversation
            self.source = Data(SHA256.hash(data: Data(source.joined(separator: "\u{0}").utf8)))
        }

        static func fileVersion(_ url: URL) -> [String]? {
            guard url.isFileURL, FileManager.default.isReadableFile(atPath: url.path),
                  let info = try? FileManager.default.attributesOfItem(atPath: url.path),
                  info[.type] as? FileAttributeType == .typeRegular,
                  let inode = info[.systemFileNumber], let size = info[.size],
                  let date = info[.modificationDate] as? Date else { return nil }
            return [url.standardizedFileURL.path, "\(inode)", "\(size)", "\(date.timeIntervalSince1970)"]
        }
    }
}

actor VideoReadingCache {
    static let shared = VideoReadingCache()
    private struct Entry {
        let ref: String
        let scope: VideoReading.Scope
        let data: Data
        let coverage: Range<Int>?
        let audioOnly: Bool
        let expires: ContinuousClock.Instant
    }
    private var entries: [Entry] = []
    private var bytes = 0

    private func expire(_ now: ContinuousClock.Instant) {
        entries.removeAll { entry in
            guard entry.expires <= now else { return false }
            bytes -= entry.data.count
            return true
        }
    }

    func get(_ ref: String?, scope: VideoReading.Scope?, now: ContinuousClock.Instant = .now) -> VideoReading.Report? {
        lookup(ref, scope: scope, now: now)?.report
    }

    func lookup(_ ref: String?, scope: VideoReading.Scope?, now: ContinuousClock.Instant = .now)
        -> (report: VideoReading.Report, coverage: Range<Int>?, audioOnly: Bool)? {
        guard let entry = find(ref, scope: scope, now: now),
              let report = try? JSONDecoder().decode(VideoReading.Report.self, from: entry.data) else { return nil }
        return (report, entry.coverage, entry.audioOnly)
    }

    func page(_ ref: String?, scope: VideoReading.Scope?) -> PageReading.Document? {
        guard let entry = find(ref, scope: scope, now: .now) else { return nil }
        return try? JSONDecoder().decode(PageReading.Document.self, from: entry.data)
    }

    private func find(_ ref: String?, scope: VideoReading.Scope?, now: ContinuousClock.Instant) -> Entry? {
        expire(now)
        guard let scope, let ref, let index = entries.firstIndex(where: { $0.ref == ref && $0.scope == scope }) else { return nil }
        let entry = entries.remove(at: index)
        entries.append(entry)
        return entry
    }

    func put(_ material: VideoReading.Report, scope: VideoReading.Scope?, coverage: Range<Int>? = nil,
             audioOnly: Bool = false, now: ContinuousClock.Instant = .now) -> String? {
        expire(now)
        let limit = 16 * 1024 * 1024
        guard let scope, material.ok, let text = material.transcript_excerpt, !text.isEmpty,
              text.utf8.count <= limit, !material.containsCredentials, !Task.isCancelled else { return nil }
        var clean = material
        clean.source_ref = nil
        clean.excerpt = nil
        clean.visual_notes = nil
        clean.evidence.removeAll { $0 == "frames" }
        return store(clean, scope: scope, coverage: coverage, audioOnly: audioOnly, now: now)
    }

    func putPage(_ page: PageReading.Document, scope: VideoReading.Scope?) -> String? {
        let now = ContinuousClock.now
        expire(now)
        guard let scope, page.hasText, !PageReading.sensitive(page.title),
              !page.blocks.contains(where: { PageReading.sensitive($0.text) || PageReading.sensitive($0.anchor ?? "") }) else { return nil }
        return store(page, scope: scope, coverage: nil, audioOnly: false, now: now)
    }

    private func store(_ material: some Encodable, scope: VideoReading.Scope, coverage: Range<Int>?,
                       audioOnly: Bool, now: ContinuousClock.Instant) -> String? {
        let limit = 16 * 1024 * 1024
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        guard let data = try? encoder.encode(material), data.count <= limit,
              data.range(of: Data("://".utf8)) == nil, !Task.isCancelled else { return nil }
        while entries.count >= 32 || bytes + data.count > limit { bytes -= entries.removeFirst().data.count }
        let ref = UUID().uuidString.lowercased()
        entries.append(Entry(ref: ref, scope: scope, data: data, coverage: coverage, audioOnly: audioOnly,
                             expires: now + .seconds(1800)))
        bytes += data.count
        return ref
    }
}
