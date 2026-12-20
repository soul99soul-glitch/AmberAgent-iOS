// macOS implementation based on the GenUI v2 host at 7559ce1d.
import Foundation

/// Whitelisted top-level Generative UI fence tags that bypass ordinary code-fence buffering
/// during segmented streaming (`segmentedBlocks`) on both iOS and macOS.
enum GenUISegmentedFenceTag: String, Equatable, Sendable, CaseIterable {
    case genui = "genui"
    case taskUI = "task-ui"
    case showWidget = "show-widget"
    case widget = "widget"
    case generativeUI = "generative-ui"

    var supportsInlineStreamingPreview: Bool { true }
}

/// Shared strict CommonMark fence classifier for segmented streaming passthrough.
///
/// Guarantees:
/// - Only top-level completed opening fence lines (0...3 leading ASCII spaces, >=3 backticks or tildes,
///   no backticks inside a backtick info string, exact whitelisted tag after horizontal-whitespace trim)
///   match as GenUI fences.
/// - Ordinary code fences, nested fences inside outer fences, math blocks, indented code (4+ spaces or tab),
///   plain JSON/HTML, and inline code spans never match.
/// - Closing fences strictly respect the opening marker character and minimum run length.
enum GenUISegmentedFenceFilter {
    struct OpeningFence: Equatable, Sendable {
        let marker: Character
        let runLength: Int
        let genUITag: GenUISegmentedFenceTag?
    }

    struct ActiveGenUIFence: Equatable, Sendable {
        let tag: GenUISegmentedFenceTag
        let marker: Character
        let runLength: Int
        let fenceStartUTF16: Int
        let bodyStartUTF16: Int
        var lastCompleteLineEndUTF16: Int
        var streamsInlinePreview: Bool {
            tag.supportsInlineStreamingPreview
        }
    }

    /// Tracks Markdown containers whose contents must stay ordinary text. Call outside
    /// fenced blocks so source lines inside a code example never change the context.
    struct BlockContext: Sendable {
        private var inMath = false
        private var htmlEnd: String?
        private var listIndent: Int?

        mutating func isTopLevel(_ line: Substring) -> Bool {
            let indent = line.prefix { $0 == " " }.count
            let body = line.dropFirst(indent)
            if let end = htmlEnd {
                if body.lowercased().contains(end) { htmlEnd = nil }
                return false
            }
            if inMath || body.hasPrefix("$$") {
                if body.hasPrefix("$$"), body.count < 4 || !body.hasSuffix("$$") { inMath.toggle() }
                return false
            }
            if let listIndent {
                if body.isEmpty || indent >= listIndent { return false }
                self.listIndent = nil
            }
            guard indent < 4, body.first != "\t", body.first != ">" else { return false }
            if body.first == "<" {
                let lower = body.lowercased()
                for (start, end) in [("<!--", "-->"), ("<script", "</script>"), ("<pre", "</pre>"), ("<style", "</style>"), ("<textarea", "</textarea>")] where lower.hasPrefix(start) {
                    if !lower.contains(end) { htmlEnd = end }
                    return false
                }
                let name = lower.dropFirst().prefix { $0.isASCII && $0.isLetter }
                if ["div", "table", "section", "article", "details", "figure", "ul", "ol", "li", "p", "html", "head", "body"].contains(String(name)),
                   !lower.contains("</\(name)>") {
                    htmlEnd = "</\(name)>"
                    return false
                }
            }
            let number = body.prefix { $0.isASCII && $0.isNumber }.count
            let marker = body.dropFirst(number).first
            let markerLength = number + 1
            if (number == 0 && (marker == "-" || marker == "+" || marker == "*")
                || (1...9).contains(number) && (marker == "." || marker == ")")),
               body.dropFirst(markerLength).first == " " {
                listIndent = indent + markerLength + 1
            }
            return true
        }
    }

    /// Keeps source offsets and persisted Markdown intact. Wave 1 can present the
    /// surrounding text and a readable fallback while the v2 renderer is unavailable.
    static func displayText(_ text: String, streaming: Bool) -> String {
        guard text.contains("genui") else { return text }
        var output = ""
        var copyFrom = text.startIndex
        var start = text.startIndex
        var open: OpeningFence?
        var context = BlockContext()
        while start < text.endIndex {
            let end = text[start...].firstIndex(where: \.isNewline) ?? text.endIndex
            let next = end < text.endIndex ? text.index(after: end) : end
            let line = text[start..<end]
            if let fence = open {
                if isClosingFence(line, marker: fence.marker, minLength: fence.runLength),
                   next != end || !streaming {
                    open = nil
                    if fence.genUITag == .genui {
                        output += "界面暂不可用。\n\n"
                        copyFrom = next
                    }
                }
            } else if context.isTopLevel(line), let fence = parseOpeningFence(line), next != end {
                open = fence
                if fence.genUITag == .genui {
                    output += text[copyFrom..<start]
                    copyFrom = text.endIndex
                }
            }
            start = next
        }
        if open?.genUITag == .genui, !streaming { output += "界面暂不可用。" }
        return output + text[copyFrom...]
    }

    static func mayStartFence(_ line: Substring) -> Bool {
        guard let body = dropUpToThreeLeadingSpaces(line),
              let marker = body.first, marker == "`" || marker == "~" else { return false }
        return body.allSatisfy { $0 == marker } || parseOpeningFence(line) != nil
    }

    static func parseOpeningFence<S: StringProtocol>(_ rawLine: S) -> OpeningFence? {
        guard let afterIndent = dropUpToThreeLeadingSpaces(rawLine) else { return nil }
        guard let marker = afterIndent.first, marker == "`" || marker == "~" else { return nil }
        let runLength = afterIndent.prefix { $0 == marker }.count
        guard runLength >= 3 else { return nil }
        let infoSlice = afterIndent.dropFirst(runLength)
        // CommonMark: backtick fence info strings cannot contain backtick characters.
        if marker == "`", infoSlice.contains("`") {
            return nil
        }
        let info = trimHorizontalWhitespace(infoSlice)
        let tag = GenUISegmentedFenceTag(rawValue: String(info))
        return OpeningFence(marker: marker, runLength: runLength, genUITag: tag)
    }

    static func isClosingFence<S: StringProtocol>(
        _ rawLine: S,
        marker: Character,
        minLength: Int
    ) -> Bool {
        guard let afterIndent = dropUpToThreeLeadingSpaces(rawLine) else { return false }
        guard afterIndent.first == marker else { return false }
        let runLength = afterIndent.prefix { $0 == marker }.count
        guard runLength >= minLength else { return false }
        return trimHorizontalWhitespace(afterIndent.dropFirst(runLength)).isEmpty
    }

    /// Returns `true` if an incomplete trailing line inside an open fence could still become
    /// its closing fence once more characters or a newline arrive (e.g. `` ` ``, `` `` ``, ```` ``` ````).
    static func trailingLineMayBecomeClosingFence<S: StringProtocol>(
        _ rawLine: S,
        marker: Character
    ) -> Bool {
        guard let afterIndent = dropUpToThreeLeadingSpaces(rawLine) else { return false }
        let trimmedEnd = trimTrailingHorizontalWhitespace(afterIndent)
        guard !trimmedEnd.isEmpty else { return true }
        return trimmedEnd.allSatisfy { $0 == marker }
    }

    private static func dropUpToThreeLeadingSpaces<S: StringProtocol>(_ line: S) -> S.SubSequence? {
        var idx = line.startIndex
        var spaces = 0
        while idx < line.endIndex {
            let ch = line[idx]
            if ch == " " {
                spaces += 1
                if spaces > 3 { return nil }
                idx = line.index(after: idx)
            } else if ch == "\t" {
                return nil
            } else {
                break
            }
        }
        return line[idx...]
    }

    static func trimHorizontalWhitespace<S: StringProtocol>(_ slice: S) -> S.SubSequence {
        var start = slice.startIndex
        let end = slice.endIndex
        while start < end, slice[start] == " " || slice[start] == "\t" {
            start = slice.index(after: start)
        }
        var sliceEnd = end
        while sliceEnd > start {
            let prev = slice.index(before: sliceEnd)
            guard slice[prev] == " " || slice[prev] == "\t" else { break }
            sliceEnd = prev
        }
        return slice[start..<sliceEnd]
    }

    private static func trimTrailingHorizontalWhitespace<S: StringProtocol>(_ slice: S) -> S.SubSequence {
        var sliceEnd = slice.endIndex
        while sliceEnd > slice.startIndex {
            let prev = slice.index(before: sliceEnd)
            guard slice[prev] == " " || slice[prev] == "\t" else { break }
            sliceEnd = prev
        }
        return slice[slice.startIndex..<sliceEnd]
    }
}
