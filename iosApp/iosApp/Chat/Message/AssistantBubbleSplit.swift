import Foundation
#if os(iOS)
@preconcurrency import Shared
#endif

let ASSISTANT_BUBBLE_SPLIT_TAG = "<amber-split/>"

let ASSISTANT_BUBBLE_SPLIT_PROMPT = """
气泡分条节奏：
- 讲同一件事（包含说明、步骤、小标题、列表、代码块、总结等）时，保持在同一个气泡里完整说完，正常用空行分段即可，不要拆条。
- 只有像真人在聊天里那样自然换气、顺嘴换话题，或补一句碎碎念/关心时，才在两段之间单独另起一行写 \(ASSISTANT_BUBBLE_SPLIT_TAG) 拆成下一条气泡。
- 宁少勿碎：大多数回复 1 条说完即可，确实需要拆时一般 2 条（最多不超过 3 条）；不要在代码块或公式内部使用 \(ASSISTANT_BUBBLE_SPLIT_TAG)，也不要把小标题或分隔线单独拆成一个气泡。
"""

private enum AssistantBubbleSplitMatcher {
    static let splitTagRegex = try! NSRegularExpression(pattern: #"(?i)<amber-split\s*/?>"#)
    static let headingLineRegex = try! NSRegularExpression(pattern: #"^#{1,6}\s+\S"#)
    static let ruleLineRegex = try! NSRegularExpression(pattern: #"^(?:-{3,}|\*{3,}|_{3,})$"#)
    static let splitTagLower = "<amber-split/>"
    static let splitTagAltLower = "<amber-split>"

    static func mightContainSplitTag(
        in text: String,
        allowIncompleteStreamingTail: Bool
    ) -> Bool {
        let utf8 = text.utf8
        if let fast = utf8.withContiguousStorageIfAvailable({ buffer in
            scanUTF8ForSplitTagCandidate(buffer, allowIncompleteTail: allowIncompleteStreamingTail)
        }) {
            return fast
        }
        let bytes = Array(utf8)
        return bytes.withUnsafeBufferPointer { buffer in
            scanUTF8ForSplitTagCandidate(buffer, allowIncompleteTail: allowIncompleteStreamingTail)
        }
    }

    /// Zero-allocation UTF-8 scan: returns `true` only when case-insensitive `<amber-split`
    /// appears anywhere in the buffer, or (in streaming mode) `<` starts a trailing prefix
    /// of `<amber-split/>` within the final 13 bytes.
    private static func scanUTF8ForSplitTagCandidate(
        _ buffer: UnsafeBufferPointer<UInt8>,
        allowIncompleteTail: Bool
    ) -> Bool {
        let count = buffer.count
        guard count > 0 else { return false }
        // `<amber-split` = 12 ASCII bytes:
        // 0x3C '<', 0x61 'a', 0x6D 'm', 0x62 'b', 0x65 'e', 0x72 'r',
        // 0x2D '-', 0x73 's', 0x70 'p', 0x6C 'l', 0x69 'i', 0x74 't'
        var i = 0
        while i < count {
            if buffer[i] == 0x3C {
                let remaining = count - i
                if remaining >= 12 {
                    if (buffer[i + 1] | 0x20) == 0x61 &&
                        (buffer[i + 2] | 0x20) == 0x6D &&
                        (buffer[i + 3] | 0x20) == 0x62 &&
                        (buffer[i + 4] | 0x20) == 0x65 &&
                        (buffer[i + 5] | 0x20) == 0x72 &&
                        buffer[i + 6] == 0x2D &&
                        (buffer[i + 7] | 0x20) == 0x73 &&
                        (buffer[i + 8] | 0x20) == 0x70 &&
                        (buffer[i + 9] | 0x20) == 0x6C &&
                        (buffer[i + 10] | 0x20) == 0x69 &&
                        (buffer[i + 11] | 0x20) == 0x74 {
                        return true
                    }
                }
                if allowIncompleteTail && remaining <= 13 {
                    return true
                }
            }
            i += 1
        }
        return false
    }

    static func containsSplitTag(_ text: String) -> Bool {
        guard mightContainSplitTag(in: text, allowIncompleteStreamingTail: false) else { return false }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return splitTagRegex.firstMatch(in: text, range: range) != nil
    }

    static func matchesFull(_ regex: NSRegularExpression, in text: String) -> Bool {
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let match = regex.firstMatch(in: text, range: range) else { return false }
        return match.range.location == 0 && match.range.length == range.length
    }

    static func containsMatch(_ regex: NSRegularExpression, in text: String) -> Bool {
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.firstMatch(in: text, range: range) != nil
    }

    static func splitByTag(_ line: String) -> [String] {
        let range = NSRange(line.startIndex..<line.endIndex, in: line)
        let matches = splitTagRegex.matches(in: line, range: range)
        guard !matches.isEmpty else { return [line] }
        var parts: [String] = []
        parts.reserveCapacity(matches.count + 1)
        var cursor = line.startIndex
        for match in matches {
            guard let swiftRange = Range(match.range, in: line) else { continue }
            parts.append(String(line[cursor..<swiftRange.lowerBound]))
            cursor = swiftRange.upperBound
        }
        parts.append(String(line[cursor..<line.endIndex]))
        return parts
    }
}

/// Splits an assistant reply into multiple chat bubbles **only** at explicit `<amber-split/>`
/// markers emitted by the model outside fenced code blocks and `$$` display math blocks.
///
/// Replies without `<amber-split/>` always remain a single unified bubble regardless of blank lines,
/// headings, lists, or horizontal rules — eliminating mid-stream shattering and post-stream snap-back.
func splitExplicitAssistantBubbles(
    text: String,
    stripIncompleteStreamingTail: Bool = false
) -> [String] {
    if isBlank(text) { return [] }
    if !text.utf8.contains(0x0D) &&
        !AssistantBubbleSplitMatcher.mightContainSplitTag(
            in: text,
            allowIncompleteStreamingTail: stripIncompleteStreamingTail
        ) {
        return [text.trimmingCharacters(in: .whitespacesAndNewlines)]
    }
    let rawSegments = scanExplicitSegments(
        text: text,
        stripIncompleteStreamingTail: stripIncompleteStreamingTail
    )
    if rawSegments.isEmpty { return [] }
    if rawSegments.count == 1 { return rawSegments }

    var cleaned: [String] = []
    cleaned.reserveCapacity(rawSegments.count)
    var pendingHeading: String? = nil

    for segment in rawSegments {
        if isStandaloneRuleSegment(segment) { continue }
        if isStandaloneHeadingSegment(segment) {
            if let existing = pendingHeading {
                pendingHeading = "\(existing)\n\n\(segment)"
            } else {
                pendingHeading = segment
            }
            continue
        }
        let merged: String
        if let heading = pendingHeading {
            merged = "\(heading)\n\n\(segment)"
            pendingHeading = nil
        } else {
            merged = segment
        }
        cleaned.append(merged)
    }

    if let heading = pendingHeading {
        if !cleaned.isEmpty {
            cleaned[cleaned.count - 1] = "\(cleaned[cleaned.count - 1])\n\n\(heading)"
        } else {
            cleaned.append(heading)
        }
    }
    return cleaned
}

/// Replaces explicit `<amber-split/>` markers outside code/math fences with clean paragraph breaks
/// (`\n\n`) for non-bubble views, clipboard copy, quote blocks, export, summaries, and notifications.
func stripAssistantBubbleSplitMarkers(
    text: String,
    stripIncompleteStreamingTail: Bool = false
) -> String {
    if text.isEmpty { return text }
    if !AssistantBubbleSplitMatcher.mightContainSplitTag(
        in: text,
        allowIncompleteStreamingTail: stripIncompleteStreamingTail
    ) {
        return text
    }
    let segments = scanExplicitSegments(
        text: text,
        stripIncompleteStreamingTail: stripIncompleteStreamingTail,
        preserveExactWhenNoTag: true
    )
    switch segments.count {
    case 0:
        return ""
    case 1:
        return segments[0]
    default:
        return segments.joined(separator: "\n\n")
    }
}

/// Returns true if `trimmedLine` is a standalone `<amber-split/>` marker line.
func isStandaloneAssistantBubbleSplitLine(_ trimmedLine: String) -> Bool {
    guard trimmedLine.utf8.first == 0x3C else { return false }
    if let fast = trimmedLine.utf8.withContiguousStorageIfAvailable({ buffer -> Bool? in
        isStandaloneAssistantBubbleSplitUTF8(buffer, start: 0, end: buffer.count)
    }), let result = fast {
        return result
    }
    guard trimmedLine.utf8.last == 0x3E, trimmedLine.utf8.count >= 13 else { return false }
    return AssistantBubbleSplitMatcher.matchesFull(AssistantBubbleSplitMatcher.splitTagRegex, in: trimmedLine)
}

/// Zero-allocation UTF-8 matcher for `(?i)^<amber-split\s*/?>$`.
/// Returns `nil` only if non-ASCII bytes appear in the trailing whitespace gap
/// so the caller can fall back to `NSRegularExpression`.
func isStandaloneAssistantBubbleSplitUTF8(
    _ buffer: UnsafeBufferPointer<UInt8>,
    start: Int,
    end: Int
) -> Bool? {
    let length = end - start
    guard length >= 13, buffer[start] == 0x3C, buffer[end - 1] == 0x3E else {
        return false
    }
    // Match `<amber-split` case-insensitively (12 ASCII bytes).
    @inline(__always)
    func eqLower(_ byte: UInt8, _ expectedLower: UInt8) -> Bool {
        (byte | 0x20) == expectedLower
    }
    guard eqLower(buffer[start + 1], 0x61), // a
          eqLower(buffer[start + 2], 0x6D), // m
          eqLower(buffer[start + 3], 0x62), // b
          eqLower(buffer[start + 4], 0x65), // e
          eqLower(buffer[start + 5], 0x72), // r
          buffer[start + 6] == 0x2D,        // -
          eqLower(buffer[start + 7], 0x73), // s
          eqLower(buffer[start + 8], 0x70), // p
          eqLower(buffer[start + 9], 0x6C), // l
          eqLower(buffer[start + 10], 0x69), // i
          eqLower(buffer[start + 11], 0x74)  // t
    else {
        return false
    }
    var idx = start + 12
    let lastIdx = end - 1
    while idx < lastIdx {
        let b = buffer[idx]
        if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D || b == 0x0B || b == 0x0C {
            idx += 1
        } else if b == 0x2F { // '/'
            return idx + 1 == lastIdx
        } else if b >= 0x80 {
            return nil
        } else {
            return false
        }
    }
    return idx == lastIdx
}

private func scanExplicitSegments(
    text: String,
    stripIncompleteStreamingTail: Bool,
    preserveExactWhenNoTag: Bool = false
) -> [String] {
    var sawTagOrTail = false
    var segments: [String] = []
    var current = ""
    var fenceChar: Character? = nil
    var fenceLen = 0
    var insideMath = false

    func flushSegment() {
        let seg = current.trimmingCharacters(in: .whitespacesAndNewlines)
        if !seg.isEmpty { segments.append(seg) }
        current.removeAll(keepingCapacity: true)
    }

    let lines = splitLinesPreservingCRLF(text)
    for (i, rawLine) in lines.enumerated() {
        let isLastLine = i == lines.count - 1
        let lineTrimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)

        if !insideMath && fenceChar == nil {
            if let fc = lineTrimmed.first, fc == "`" || fc == "~" {
                let run = lineTrimmed.prefix { $0 == fc }.count
                if run >= 3 {
                    fenceChar = fc
                    fenceLen = run
                    appendLine(&current, rawLine)
                    continue
                }
            }
            if lineTrimmed.hasPrefix("$$") {
                let singleLineMath = lineTrimmed.count >= 4 && lineTrimmed.hasSuffix("$$")
                if !singleLineMath { insideMath = true }
                appendLine(&current, rawLine)
                continue
            }

            let lineToProcess: String
            if isLastLine && stripIncompleteStreamingTail {
                let stripped = stripIncompleteTagTail(rawLine)
                if stripped.count != rawLine.count { sawTagOrTail = true }
                lineToProcess = stripped
            } else {
                lineToProcess = rawLine
            }

            if AssistantBubbleSplitMatcher.containsSplitTag(lineToProcess) {
                sawTagOrTail = true
                let parts = AssistantBubbleSplitMatcher.splitByTag(lineToProcess)
                for (idx, part) in parts.enumerated() {
                    if idx > 0 { flushSegment() }
                    if !isBlank(part) {
                        appendLine(&current, trimTrailingWhitespace(part))
                    }
                }
                continue
            }

            appendLine(&current, lineToProcess)
        } else if let fc = fenceChar {
            if lineTrimmed.count >= fenceLen && lineTrimmed.allSatisfy({ $0 == fc }) {
                fenceChar = nil
                fenceLen = 0
            }
            appendLine(&current, rawLine)
        } else {
            if lineTrimmed.contains("$$") {
                insideMath = false
            }
            appendLine(&current, rawLine)
        }
    }

    if preserveExactWhenNoTag && !sawTagOrTail {
        return [text]
    }
    flushSegment()
    return segments
}

private func splitLinesPreservingCRLF(_ text: String) -> [String] {
    var lines: [String] = []
    let scalars = text.unicodeScalars
    var lineStart = scalars.startIndex
    var cursor = scalars.startIndex
    while cursor < scalars.endIndex {
        if scalars[cursor] == "\n" {
            var lineEnd = cursor
            while lineEnd > lineStart {
                let prev = scalars.index(before: lineEnd)
                if scalars[prev] == "\r" {
                    lineEnd = prev
                } else {
                    break
                }
            }
            lines.append(String(scalars[lineStart..<lineEnd]))
            cursor = scalars.index(after: cursor)
            lineStart = cursor
        } else {
            cursor = scalars.index(after: cursor)
        }
    }
    var lineEnd = scalars.endIndex
    while lineEnd > lineStart {
        let prev = scalars.index(before: lineEnd)
        if scalars[prev] == "\r" {
            lineEnd = prev
        } else {
            break
        }
    }
    lines.append(String(scalars[lineStart..<lineEnd]))
    return lines
}

private func appendLine(_ target: inout String, _ line: String) {
    if !target.isEmpty { target.append("\n") }
    target.append(line)
}

private func stripIncompleteTagTail(_ line: String) -> String {
    guard let lt = line.lastIndex(of: "<") else { return line }
    let tail = String(line[lt...])
    let tailLower = tail.lowercased()
    let matchesPrefix =
        AssistantBubbleSplitMatcher.splitTagLower.hasPrefix(tailLower)
        || AssistantBubbleSplitMatcher.splitTagAltLower.hasPrefix(tailLower)
    if !matchesPrefix { return line }
    // Avoid stripping a lone trailing '<' mid-sentence (e.g. "x <"), only strip lone '<'
    // when it starts the line; once 2+ chars match ("<a", "<am", ...), always hide it.
    let prefix = String(line[..<lt])
    if tail.count == 1 && !isBlank(prefix) { return line }
    return trimTrailingWhitespace(prefix)
}

private func isStandaloneRuleSegment(_ segment: String) -> Bool {
    let nonBlank = splitLinesPreservingCRLF(segment)
        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        .filter { !$0.isEmpty }
    return !nonBlank.isEmpty && nonBlank.allSatisfy {
        AssistantBubbleSplitMatcher.matchesFull(AssistantBubbleSplitMatcher.ruleLineRegex, in: $0)
    }
}

private func isStandaloneHeadingSegment(_ segment: String) -> Bool {
    let nonBlank = splitLinesPreservingCRLF(segment)
        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        .filter { !$0.isEmpty }
    return !nonBlank.isEmpty && nonBlank.allSatisfy {
        AssistantBubbleSplitMatcher.containsMatch(AssistantBubbleSplitMatcher.headingLineRegex, in: $0)
    }
}

private func isBlank(_ text: String) -> Bool {
    text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
}

private func trimTrailingWhitespace(_ text: String) -> String {
    var end = text.endIndex
    while end > text.startIndex {
        let prev = text.index(before: end)
        if text[prev].isWhitespace {
            end = prev
        } else {
            break
        }
    }
    return String(text[..<end])
}

#if os(iOS)
extension UIMessage {
    /// Visible plain/markdown text with explicit assistant bubble split markers cleanly stripped.
    func plainDisplayText(stripIncompleteStreamingTail: Bool = false) -> String {
        let raw = toText()
        return role == MessageRole.assistant
            ? stripAssistantBubbleSplitMarkers(text: raw, stripIncompleteStreamingTail: stripIncompleteStreamingTail)
            : raw
    }
}
#endif
