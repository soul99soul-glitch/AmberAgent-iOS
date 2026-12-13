import Foundation

/// Whitelisted top-level Generative UI fence tags that bypass ordinary code-fence buffering
/// during segmented streaming (`segmentedBlocks`) on both iOS and macOS.
enum GenUISegmentedFenceTag: String, Equatable, Sendable, CaseIterable {
    case genui = "genui"
    case taskUI = "task-ui"
    case showWidget = "show-widget"
    case widget = "widget"
    case generativeUI = "generative-ui"

    /// Whether existing streaming inline preview renderers (`IOSGenerativeWidgetParser` /
    /// `IOSIntelligentUIProtocol`) can directly consume unclosed fence payloads opened with `marker`.
    /// When `false` (e.g. `genui` v2 JSONL before Wave 2 renderer lands, or tilde fences not parsed
    /// by v1 parsers), the fence stays isolated from prose so raw fence syntax is never flushed as prose.
    func supportsInlineStreamingPreview(marker: Character, runLength: Int) -> Bool {
        guard marker == "`" else { return false }
        switch self {
        case .taskUI:
            return runLength >= 3
        case .showWidget, .widget, .generativeUI:
            return runLength == 3
        case .genui:
            return false
        }
    }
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
            tag.supportsInlineStreamingPreview(marker: marker, runLength: runLength)
        }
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
        let tag = GenUISegmentedFenceTag(rawValue: info.lowercased())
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
