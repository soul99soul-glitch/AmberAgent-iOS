import Foundation

/// Pure-domain speech text normalization shared by chat read-aloud and voice calls.
/// Strips `<amber-split/>`, Markdown syntax, fenced code blocks, large tables, long URLs,
/// and emoji so TTS sounds natural instead of reading engineering punctuation aloud.
enum SpeechTextNormalizer {
    static let codeBlockSpokenCue = "代码片段我放在聊天记录里了。"
    static let tableSpokenCue = "表格内容我放在聊天记录里了。"
    static let linkSpokenCue = "相关链接已放在记录里"

    /// Filter the cumulative reply before computing speech deltas. An open reasoning
    /// block stays silent until its closing tag arrives in a later snapshot.
    static func assistantReply(_ raw: String, streaming: Bool = false) -> String {
        var text = raw
        if text.contains("<") {
            text = text.replacingOccurrences(
                of: #"(?is)<think\b[^>]*>.*?(?:</think\s*>|\z)"#, with: "", options: .regularExpression
            )
            if streaming, let start = text.lastIndex(of: "<") {
                let tail = text[start...].lowercased()
                if "<think>".hasPrefix(tail) || (tail.hasPrefix("<think") && !tail.contains(">")) {
                    text.removeSubrange(start...)
                }
            }
        }
        if streaming {
            let start = text.lastIndex(of: "\n").map { text.index(after: $0) } ?? text.startIndex
            let tail = text[start...].trimmingCharacters(in: .whitespaces)
            if !tail.isEmpty && ("正在思考中".hasPrefix(tail) || "思考中".hasPrefix(tail)) {
                text.removeSubrange(start...)
            }
        }
        return text.replacingOccurrences(
            of: #"(?m)^\h*(?:正在思考中?|思考中)[.…。\h]*(?:·[^\r\n]*)?(?:\r?\n|\z)"#,
            with: "", options: .regularExpression
        )
    }

    static func normalizeForSpeech(_ raw: String) -> String {
        var text = assistantReply(stripAssistantBubbleSplitMarkers(text: raw, stripIncompleteStreamingTail: true))
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return "" }

        // 1. Replace fenced code blocks (closed and unclosed trailing fences).
        text = replaceFencedCodeBlocks(in: text)

        // 2. Replace Markdown tables (2+ pipe rows including a separator row).
        text = replaceMarkdownTables(in: text)

        // 3. Markdown images: ![alt](url) -> keep short alt if useful, otherwise remove.
        text = replaceRegex(in: text, pattern: #"!\[([^\]]*)\]\([^)]+\)"#) { groups in
            let alt = groups.first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return alt.isEmpty || alt.count > 24 ? " " : " \(alt) "
        }

        // 4. Markdown links: [label](url) -> label.
        text = replaceRegex(in: text, pattern: #"\[([^\]]+)\]\((https?:\/\/[^)\s]+|[^)\s]+)\)"#) { groups in
            groups.first ?? ""
        }

        // 5. Raw URLs -> short domain or natural spoken placeholder.
        text = replaceRegex(in: text, pattern: #"https?:\/\/[^\s\)\]>，。！？；：、]+"#) { groups in
            guard let full = groups.first else { return linkSpokenCue }
            if full.count >= 28 {
                return linkSpokenCue
            }
            if let host = URL(string: full)?.host, !host.isEmpty {
                return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
            }
            return linkSpokenCue
        }

        // 6. Strip inline code backticks while preserving inner identifier text.
        text = text.replacingOccurrences(of: "`", with: "")

        // 7. Strip simple HTML tags (e.g. <br>, <b>, </span>).
        text = replaceRegex(in: text, pattern: #"</?[a-zA-Z][a-zA-Z0-9_-]*(?:\s[^>]*)?/?>"#) { _ in " " }

        // 8. Strip line-level Markdown syntax (headings, blockquotes, list markers, HRs).
        let lines = text.components(separatedBy: .newlines).map { line -> String in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if isHorizontalRule(trimmed) { return "" }
            var current = line
            current = stripLeadingRegex(current, pattern: #"^\s{0,3}#{1,6}\s+"#)
            current = stripLeadingRegex(current, pattern: #"^\s*(?:>\s?)+"#)
            current = stripLeadingRegex(current, pattern: #"^\s*[-*+]\s+"#)
            current = stripLeadingRegex(current, pattern: #"^\s*\d+[.)]\s+"#)
            return current
        }
        text = lines.joined(separator: "\n")

        // 9. Strip emphasis / strikethrough markers (**bold**, __bold__, ~~del~~, *italic*).
        text = text.replacingOccurrences(of: "**", with: "")
        text = text.replacingOccurrences(of: "__", with: "")
        text = text.replacingOccurrences(of: "~~", with: "")
        text = replaceRegex(in: text, pattern: #"(?<!\w)\*([^*\n]+)\*(?!\w)"#) { $0.first ?? "" }
        text = replaceRegex(in: text, pattern: #"(?<!\w)_([^_\n]+)_(?!\w)"#) { $0.first ?? "" }

        // 10. Remove emoji scalars while keeping digits, CJK, Latin, and punctuation.
        text = stripEmoji(from: text)

        // 11. Collapse repeated whitespace while preserving paragraph breaks.
        text = collapseWhitespace(in: text)
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Helpers

    private static func replaceFencedCodeBlocks(in text: String) -> String {
        let lines = text.components(separatedBy: .newlines)
        var output: [String] = []
        var inFence = false
        var activeFenceChar: Character = "`"
        var activeFenceCount = 3

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if !inFence {
                if let fence = leadingFence(in: trimmed) {
                    inFence = true
                    activeFenceChar = fence.char
                    activeFenceCount = fence.count
                    output.append(codeBlockSpokenCue)
                } else {
                    output.append(line)
                }
            } else {
                if isClosingFence(trimmed, char: activeFenceChar, minCount: activeFenceCount) {
                    inFence = false
                }
            }
        }
        return output.joined(separator: "\n")
    }

    private static func leadingFence(in trimmed: String) -> (char: Character, count: Int)? {
        guard let first = trimmed.first, first == "`" || first == "~" else { return nil }
        let count = trimmed.prefix(while: { $0 == first }).count
        guard count >= 3 else { return nil }
        return (first, count)
    }

    private static func isClosingFence(_ trimmed: String, char: Character, minCount: Int) -> Bool {
        let count = trimmed.prefix(while: { $0 == char }).count
        guard count >= minCount else { return false }
        return trimmed.dropFirst(count).trimmingCharacters(in: .whitespaces).isEmpty
    }

    private static func replaceMarkdownTables(in text: String) -> String {
        let lines = text.components(separatedBy: .newlines)
        var output: [String] = []
        var index = 0

        while index < lines.count {
            if index + 1 < lines.count,
               isTableRow(lines[index]),
               isTableSeparatorRow(lines[index + 1]) {
                output.append(tableSpokenCue)
                index += 2
                while index < lines.count, isTableRow(lines[index]) {
                    index += 1
                }
            } else {
                output.append(lines[index])
                index += 1
            }
        }
        return output.joined(separator: "\n")
    }

    private static func isTableRow(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.contains("|") else { return false }
        let cells = trimmed.split(separator: "|", omittingEmptySubsequences: true)
        return cells.count >= 2
    }

    private static func isTableSeparatorRow(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.contains("-"), trimmed.contains("|") else { return false }
        let allowed = CharacterSet(charactersIn: "|-: ")
        return trimmed.unicodeScalars.allSatisfy { allowed.contains($0) }
    }

    private static func isHorizontalRule(_ trimmed: String) -> Bool {
        guard trimmed.count >= 3 else { return false }
        let stripped = trimmed.replacingOccurrences(of: " ", with: "")
        guard stripped.count >= 3, let first = stripped.first, first == "-" || first == "*" || first == "_" else {
            return false
        }
        return stripped.allSatisfy { $0 == first }
    }

    private static func stripEmoji(from text: String) -> String {
        var result = String.UnicodeScalarView()
        result.reserveCapacity(text.unicodeScalars.count)
        for scalar in text.unicodeScalars {
            // Skip variation selectors and zero-width joiners used by emoji sequences.
            if scalar.value == 0xFE0F || scalar.value == 0x200D {
                continue
            }
            // Skip true pictographic emoji while keeping ASCII digits (#, *, 0-9).
            if scalar.properties.isEmojiPresentation || (scalar.properties.isEmoji && !scalar.isASCII) {
                continue
            }
            result.append(scalar)
        }
        return String(result)
    }

    private static func collapseWhitespace(in text: String) -> String {
        let lines = text.components(separatedBy: .newlines).map { line -> String in
            let collapsed = line.replacingOccurrences(
                of: #"[ \t]{2,}"#,
                with: " ",
                options: .regularExpression
            )
            return collapsed.trimmingCharacters(in: .whitespaces)
        }
        var merged: [String] = []
        var lastWasEmpty = false
        for line in lines {
            if line.isEmpty {
                if !lastWasEmpty, !merged.isEmpty {
                    merged.append("")
                }
                lastWasEmpty = true
            } else {
                merged.append(line)
                lastWasEmpty = false
            }
        }
        return merged.joined(separator: "\n")
    }

    private static func stripLeadingRegex(_ input: String, pattern: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else { return input }
        let range = NSRange(input.startIndex..<input.endIndex, in: input)
        return regex.stringByReplacingMatches(in: input, options: [], range: range, withTemplate: "")
    }

    private static func replaceRegex(
        in input: String,
        pattern: String,
        transform: ([String]) -> String
    ) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else { return input }
        let nsInput = input as NSString
        let matches = regex.matches(in: input, options: [], range: NSRange(location: 0, length: nsInput.length))
        guard !matches.isEmpty else { return input }

        var output = ""
        var cursor = 0
        for match in matches {
            if match.range.location > cursor {
                output += nsInput.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
            }
            var groups: [String] = []
            if match.numberOfRanges > 1 {
                for groupIdx in 1..<match.numberOfRanges {
                    let r = match.range(at: groupIdx)
                    groups.append(r.location != NSNotFound ? nsInput.substring(with: r) : "")
                }
            } else {
                groups.append(nsInput.substring(with: match.range))
            }
            output += transform(groups)
            cursor = match.range.location + match.range.length
        }
        if cursor < nsInput.length {
            output += nsInput.substring(from: cursor)
        }
        return output
    }
}

/// Low-latency streaming sentence chunker for TTS.
///
/// - **First chunk (fast-start)**: emits as soon as a sentence terminator (`。！？!?\n`) appears
///   with at least `firstChunkMinChars` (6) characters, or at a clause boundary (`，、；,;：:`)
///   once buffered length exceeds `firstChunkClauseThreshold` (18) characters.
/// - **Subsequent chunks**: emits on sentence boundaries targeting 20–60 characters for natural
///   prosody, avoiding choppy micro-segments.
struct StreamingSentenceChunker: Sendable {
    static let firstChunkMinChars = 6
    static let firstChunkClauseThreshold = 18
    static let subsequentMinChars = 20
    static let subsequentMaxChars = 60

    private static let sentenceEndChars: Set<Character> = ["。", "！", "？", "!", "?", "\n"]
    private static let clauseBoundaryChars: Set<Character> = ["，", "、", "；", ",", ";", "：", ":"]

    private var rawBuffer = ""
    private var hasEmittedFirstChunk = false
    private var insideFence = false
    private var emittedFenceCue = false

    init() {}

    mutating func reset() {
        rawBuffer.removeAll(keepingCapacity: true)
        hasEmittedFirstChunk = false
        insideFence = false
        emittedFenceCue = false
    }

    mutating func append(_ delta: String) -> [String] {
        guard !delta.isEmpty else { return [] }
        rawBuffer.append(delta)
        return drainReadyChunks()
    }

    mutating func finish() -> [String] {
        var emitted = drainReadyChunks()
        let cleaned = SpeechTextNormalizer.normalizeForSpeech(rawBuffer)
        rawBuffer.removeAll(keepingCapacity: false)
        insideFence = false
        emittedFenceCue = false
        if !cleaned.isEmpty {
            hasEmittedFirstChunk = true
            emitted.append(cleaned)
        }
        return emitted
    }

    private mutating func drainReadyChunks() -> [String] {
        var chunks: [String] = []

        // Guard against splitting inside an open Markdown code fence.
        let fenceCount = countCodeFenceLines(in: rawBuffer)
        if fenceCount % 2 == 1 {
            insideFence = true
            // Emit anything cleanly before the opening fence so speech starts without waiting.
            if let fenceRange = rawBuffer.range(of: "```") {
                let beforeFence = String(rawBuffer[..<fenceRange.lowerBound])
                let normalizedBefore = SpeechTextNormalizer.normalizeForSpeech(beforeFence)
                if !normalizedBefore.isEmpty {
                    chunks.append(normalizedBefore)
                    hasEmittedFirstChunk = true
                }
                rawBuffer = String(rawBuffer[fenceRange.lowerBound...])
            }
            if !emittedFenceCue {
                emittedFenceCue = true
                chunks.append(SpeechTextNormalizer.codeBlockSpokenCue)
                hasEmittedFirstChunk = true
            }
            return chunks
        } else if insideFence {
            // Fence just closed: consume up through the closing fence line and discard raw code.
            if let closeEnd = closingFenceEndIndex(in: rawBuffer) {
                rawBuffer = String(rawBuffer[closeEnd...])
                insideFence = false
                emittedFenceCue = false
            }
        }

        // Wait if buffer ends with a partial `<amber-split` tag so we never speak tag fragments.
        if hasIncompleteSplitTagSuffix(rawBuffer) {
            return chunks
        }

        while let cutIndex = nextCutIndex(in: rawBuffer) {
            let candidate = String(rawBuffer[..<cutIndex])
            rawBuffer = String(rawBuffer[cutIndex...])
            let normalized = SpeechTextNormalizer.normalizeForSpeech(candidate)
            if !normalized.isEmpty {
                chunks.append(normalized)
                hasEmittedFirstChunk = true
            }
        }

        return chunks
    }

    private func nextCutIndex(in buffer: String) -> String.Index? {
        guard !buffer.isEmpty else { return nil }
        let normalizedLength = SpeechTextNormalizer.normalizeForSpeech(buffer).count
        guard normalizedLength > 0 else { return nil }

        if !hasEmittedFirstChunk {
            // Fast-start rule 1: sentence end with >= 6 normalized chars.
            if let idx = firstBoundaryIndex(
                in: buffer,
                matching: Self.sentenceEndChars,
                minNormalizedChars: Self.firstChunkMinChars
            ) {
                return idx
            }
            // Fast-start rule 2: > 18 chars without sentence end -> cut at clause punctuation.
            if normalizedLength > Self.firstChunkClauseThreshold {
                if let idx = firstBoundaryIndex(
                    in: buffer,
                    matching: Self.clauseBoundaryChars,
                    minNormalizedChars: Self.firstChunkMinChars
                ) {
                    return idx
                }
                if normalizedLength >= 42 {
                    return softWhitespaceOrCharCutIndex(in: buffer, maxChars: 36)
                }
            }
            return nil
        }

        // Subsequent chunks: natural sentence boundaries targeting 20–60 chars.
        if let idx = firstBoundaryIndex(
            in: buffer,
            matching: Self.sentenceEndChars,
            minNormalizedChars: Self.subsequentMinChars
        ) {
            return idx
        }

        // Paragraph boundary with meaningful content even if slightly under 20 chars.
        if let paraRange = buffer.range(of: "\n\n") {
            let prefix = String(buffer[..<paraRange.upperBound])
            if SpeechTextNormalizer.normalizeForSpeech(prefix).count >= Self.firstChunkMinChars {
                return paraRange.upperBound
            }
        }

        // Long run without sentence end -> cut at last clause boundary within 20...60 chars.
        if normalizedLength > Self.subsequentMaxChars {
            if let idx = lastBoundaryIndex(
                in: buffer,
                matching: Self.clauseBoundaryChars,
                minNormalizedChars: Self.subsequentMinChars,
                maxNormalizedChars: Self.subsequentMaxChars
            ) {
                return idx
            }
            return softWhitespaceOrCharCutIndex(in: buffer, maxChars: Self.subsequentMaxChars)
        }

        return nil
    }

    private func firstBoundaryIndex(
        in buffer: String,
        matching delimiters: Set<Character>,
        minNormalizedChars: Int
    ) -> String.Index? {
        var idx = buffer.startIndex
        while idx < buffer.endIndex {
            let ch = buffer[idx]
            let nextIdx = buffer.index(after: idx)
            if delimiters.contains(ch), !isDecimalOrAbbreviationDot(in: buffer, at: idx) {
                let prefix = String(buffer[..<nextIdx])
                if SpeechTextNormalizer.normalizeForSpeech(prefix).count >= minNormalizedChars {
                    return nextIdx
                }
            }
            idx = nextIdx
        }
        return nil
    }

    private func lastBoundaryIndex(
        in buffer: String,
        matching delimiters: Set<Character>,
        minNormalizedChars: Int,
        maxNormalizedChars: Int
    ) -> String.Index? {
        var best: String.Index?
        var idx = buffer.startIndex
        while idx < buffer.endIndex {
            let ch = buffer[idx]
            let nextIdx = buffer.index(after: idx)
            if delimiters.contains(ch) {
                let len = SpeechTextNormalizer.normalizeForSpeech(String(buffer[..<nextIdx])).count
                if len >= minNormalizedChars && len <= maxNormalizedChars {
                    best = nextIdx
                } else if len > maxNormalizedChars {
                    break
                }
            }
            idx = nextIdx
        }
        return best
    }

    private func softWhitespaceOrCharCutIndex(in buffer: String, maxChars: Int) -> String.Index? {
        var idx = buffer.startIndex
        var count = 0
        var lastSpace: String.Index?
        while idx < buffer.endIndex && count < maxChars {
            if buffer[idx].isWhitespace {
                lastSpace = buffer.index(after: idx)
            }
            idx = buffer.index(after: idx)
            count += 1
        }
        if let lastSpace, count >= 12 {
            return lastSpace
        }
        return idx < buffer.endIndex ? idx : nil
    }

    private func isDecimalOrAbbreviationDot(in buffer: String, at index: String.Index) -> Bool {
        guard buffer[index] == "." else { return false }
        guard index > buffer.startIndex else { return false }
        let prev = buffer[buffer.index(before: index)]
        let nextIdx = buffer.index(after: index)
        if nextIdx < buffer.endIndex {
            let next = buffer[nextIdx]
            if prev.isNumber && next.isNumber { return true }
        }
        return false
    }

    private func countCodeFenceLines(in text: String) -> Int {
        text.components(separatedBy: .newlines).reduce(0) { count, line in
            line.trimmingCharacters(in: .whitespaces).hasPrefix("```") ? count + 1 : count
        }
    }

    private func closingFenceEndIndex(in text: String) -> String.Index? {
        guard let firstFence = text.range(of: "```") else { return nil }
        let afterFirstLine = text[firstFence.upperBound...].firstIndex(of: "\n") ?? text.endIndex
        guard afterFirstLine < text.endIndex else { return nil }
        guard let secondFence = text.range(of: "```", range: afterFirstLine..<text.endIndex) else { return nil }
        if let endLine = text[secondFence.upperBound...].firstIndex(of: "\n") {
            return text.index(after: endLine)
        }
        return text.endIndex
    }

    private func hasIncompleteSplitTagSuffix(_ text: String) -> Bool {
        guard let openIdx = text.lastIndex(of: "<") else { return false }
        let suffix = text[openIdx...]
        guard !suffix.contains(">") else { return false }
        let marker = "<amber-split/>"
        return marker.hasPrefix(String(suffix).lowercased())
    }
}
