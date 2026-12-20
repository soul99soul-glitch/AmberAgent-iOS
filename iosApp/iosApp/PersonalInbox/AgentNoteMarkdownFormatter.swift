import Foundation
import SwiftUI

/// Parses and cleans Markdown content for sticky-note card previews and titles so cards render
/// real bold/italic/inline-code styling while never leaking raw `**`, `###`, `` ` ``, or `[label](url)` markers.
enum AgentNoteMarkdownFormatter {
    private nonisolated static let uuidRegex = try! NSRegularExpression(
        pattern: #"[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}"#
    )
    private nonisolated static let fenceLineRegex = try! NSRegularExpression(
        pattern: #"^\s*(```|~~~).*$"#
    )
    private nonisolated static let horizontalRuleRegex = try! NSRegularExpression(
        pattern: #"^\s*([-*_])\s*(?:\1\s*){2,}$"#
    )
    private nonisolated static let headingPrefixRegex = try! NSRegularExpression(
        pattern: #"^\s*#{1,6}\s+"#
    )
    private nonisolated static let headingSuffixRegex = try! NSRegularExpression(
        pattern: #"\s+#+\s*$"#
    )
    private nonisolated static let blockquotePrefixRegex = try! NSRegularExpression(
        pattern: #"^\s*(?:>\s?)+"#
    )
    private nonisolated static let taskListPrefixRegex = try! NSRegularExpression(
        pattern: #"^\s*[-*+]\s+\[([ xX])\]\s+"#
    )
    private nonisolated static let bulletListPrefixRegex = try! NSRegularExpression(
        pattern: #"^\s*[-*+]\s+"#
    )
    private nonisolated static let horizontalSpaceCollapseRegex = try! NSRegularExpression(
        pattern: #"[ \t]{2,}"#
    )
    private nonisolated static let whitespaceCollapseRegex = try! NSRegularExpression(
        pattern: #"\s{2,}"#
    )
    private nonisolated static let escapableChars: Set<Character> = Set(#"\*`_[]()~#>"#)

    private final class PreviewCacheKey: NSObject {
        let raw: String
        let bodyFontSizeTenth: Int
        let isDark: Bool

        init(raw: String, bodyFontSizeTenth: Int, isDark: Bool) {
            self.raw = raw
            self.bodyFontSizeTenth = bodyFontSizeTenth
            self.isDark = isDark
        }

        override var hash: Int {
            var hasher = Hasher()
            hasher.combine(bodyFontSizeTenth)
            hasher.combine(isDark)
            hasher.combine(raw)
            return hasher.finalize()
        }

        override func isEqual(_ object: Any?) -> Bool {
            guard let other = object as? PreviewCacheKey else { return false }
            return bodyFontSizeTenth == other.bodyFontSizeTenth
                && isDark == other.isDark
                && raw == other.raw
        }
    }

    private final class PreviewCacheBox {
        let attributed: AttributedString
        let plain: String

        init(attributed: AttributedString, plain: String) {
            self.attributed = attributed
            self.plain = plain
        }
    }

    private nonisolated(unsafe) static let previewCache: NSCache<PreviewCacheKey, PreviewCacheBox> = {
        let cache = NSCache<PreviewCacheKey, PreviewCacheBox>()
        cache.countLimit = 256
        return cache
    }()

    nonisolated static func clearMemoryCache() {
        previewCache.removeAllObjects()
    }

    nonisolated static func sanitizeNoteBody(_ raw: String) -> String {
        let range = NSRange(raw.startIndex..., in: raw)
        let withoutUUID = uuidRegex.stringByReplacingMatches(in: raw, range: range, withTemplate: "")
        let collapsedRange = NSRange(withoutUUID.startIndex..., in: withoutUUID)
        return horizontalSpaceCollapseRegex
            .stringByReplacingMatches(in: withoutUUID, range: collapsedRange, withTemplate: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Strips raw Markdown syntax into a clean single-line string for titles and equality checks.
    nonisolated static func stripMarkdownSyntax(_ raw: String) -> String {
        plainLine(from: previewAttributedString(from: raw))
    }

    private nonisolated static func plainLine(from attributed: AttributedString) -> String {
        let plain = String(attributed.characters).replacingOccurrences(of: "\n", with: " ")
        let range = NSRange(plain.startIndex..., in: plain)
        return whitespaceCollapseRegex
            .stringByReplacingMatches(in: plain, range: range, withTemplate: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Single-pass cached preview for note cards: sanitizes and parses Markdown once, returning
    /// both the styled `AttributedString` and the stripped single-line plain string for title dedupe.
    nonisolated static func cachedCardPreview(
        from raw: String,
        bodyFontSize: CGFloat,
        boldColor: Color?,
        codeBackground: Color?,
        isDark: Bool
    ) -> (attributed: AttributedString, plain: String) {
        let key = PreviewCacheKey(
            raw: raw,
            bodyFontSizeTenth: Int((bodyFontSize * 10).rounded()),
            isDark: isDark
        )
        if let cached = previewCache.object(forKey: key) {
            return (cached.attributed, cached.plain)
        }
        let cleanBody = sanitizeNoteBody(raw)
        let attributed = previewAttributedString(
            from: cleanBody,
            bodyFontSize: bodyFontSize,
            boldColor: boldColor,
            codeBackground: codeBackground
        )
        let plain = plainLine(from: attributed)
        previewCache.setObject(PreviewCacheBox(attributed: attributed, plain: plain), forKey: key)
        return (attributed, plain)
    }

    /// Converts Markdown note content into a clean, compact `AttributedString` preview suitable for
    /// focus postcards and 2-column sticky-note cards.
    nonisolated static func previewAttributedString(
        from raw: String,
        bodyFontSize: CGFloat = 13,
        boldColor: Color? = nil,
        codeBackground: Color? = nil
    ) -> AttributedString {
        guard !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return AttributedString()
        }

        let normalizedNewlines = raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        var cleanedLines: [(line: String, isCode: Bool)] = []
        var inCodeFence = false

        for line in normalizedNewlines.components(separatedBy: "\n") {
            if matches(fenceLineRegex, in: line) {
                inCodeFence.toggle()
                continue
            }
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }
            if inCodeFence {
                cleanedLines.append((trimmed, true))
                continue
            }
            if matches(horizontalRuleRegex, in: trimmed) { continue }

            var normalized = replaceFirst(blockquotePrefixRegex, in: trimmed, with: "")
                .trimmingCharacters(in: .whitespaces)
            if matches(headingPrefixRegex, in: normalized) {
                normalized = replaceFirst(headingPrefixRegex, in: normalized, with: "")
                normalized = replaceFirst(headingSuffixRegex, in: normalized, with: "")
                    .trimmingCharacters(in: .whitespaces)
            } else if let taskChecked = matchTaskListPrefix(in: normalized) {
                let prefix = taskChecked.checked ? "✓ " : "○ "
                normalized = prefix + taskChecked.remainder.trimmingCharacters(in: .whitespaces)
            } else if matches(bulletListPrefixRegex, in: normalized) {
                normalized = "• " + replaceFirst(bulletListPrefixRegex, in: normalized, with: "")
                    .trimmingCharacters(in: .whitespaces)
            }
            if !normalized.isEmpty {
                cleanedLines.append((normalized, false))
            }
        }

        let styles = InlineStyles(
            bodyFontSize: bodyFontSize,
            boldColor: boldColor,
            codeBackground: codeBackground
        )

        var output = AttributedString()
        for (idx, item) in cleanedLines.enumerated() {
            if idx > 0 {
                output.append(AttributedString("\n"))
            }
            if item.isCode {
                output.append(styledSegment(item.line, styles: styles, kind: .code))
            } else {
                appendInlineMarkdown(
                    Array(item.line),
                    into: &output,
                    styles: styles,
                    activeKind: .plain
                )
            }
        }
        return output
    }

    // MARK: - Inline Parser

    private enum StyleKind {
        case plain
        case bold
        case italic
        case boldItalic
        case strikethrough
        case code

        func merged(with inner: StyleKind) -> StyleKind {
            switch (self, inner) {
            case (.bold, .italic), (.italic, .bold), (.boldItalic, _), (_, .boldItalic):
                return .boldItalic
            case (_, .plain):
                return self
            default:
                return inner
            }
        }
    }

    private struct InlineStyles {
        let bodyFontSize: CGFloat
        let boldColor: Color?
        let codeBackground: Color?
    }

    private nonisolated static func styledSegment(
        _ text: String,
        styles: InlineStyles,
        kind: StyleKind
    ) -> AttributedString {
        var seg = AttributedString(text)
        switch kind {
        case .plain:
            break
        case .bold:
            seg.font = .system(size: styles.bodyFontSize, weight: .semibold)
            if let boldColor = styles.boldColor {
                seg.foregroundColor = boldColor
            }
        case .italic:
            seg.font = .system(size: styles.bodyFontSize).italic()
        case .boldItalic:
            seg.font = .system(size: styles.bodyFontSize, weight: .semibold).italic()
            if let boldColor = styles.boldColor {
                seg.foregroundColor = boldColor
            }
        case .strikethrough:
            seg.strikethroughStyle = .single
        case .code:
            seg.font = .system(size: max(11, styles.bodyFontSize - 0.5), design: .monospaced)
            if let bg = styles.codeBackground {
                seg.backgroundColor = bg
            }
        }
        return seg
    }

    private nonisolated static func appendInlineMarkdown(
        _ chars: [Character],
        into output: inout AttributedString,
        styles: InlineStyles,
        activeKind: StyleKind
    ) {
        let len = chars.count
        var i = 0
        var buffer = ""

        func flushBuffer() {
            guard !buffer.isEmpty else { return }
            output.append(styledSegment(buffer, styles: styles, kind: activeKind))
            buffer.removeAll(keepingCapacity: true)
        }

        while i < len {
            let ch = chars[i]

            // 1. Escaped punctuation
            if ch == "\\", i + 1 < len, escapableChars.contains(chars[i + 1]) {
                buffer.append(chars[i + 1])
                i += 2
                continue
            }

            // 2. Inline code (`...` or ``...``)
            if ch == "`" {
                var tickCount = 1
                while i + tickCount < len && chars[i + tickCount] == "`" { tickCount += 1 }
                let closing = Array(repeating: Character("`"), count: tickCount)
                if let closeIdx = findSequence(closing, in: chars, from: i + tickCount),
                   closeIdx > i + tickCount {
                    flushBuffer()
                    let codeText = String(chars[(i + tickCount)..<closeIdx])
                        .trimmingCharacters(in: .whitespaces)
                    output.append(styledSegment(codeText, styles: styles, kind: .code))
                    i = closeIdx + tickCount
                    continue
                }
                buffer.append(String(closing))
                i += tickCount
                continue
            }

            // 3. Image ![alt](url) -> alt text
            if ch == "!", i + 1 < len, chars[i + 1] == "[",
               let bounds = findMarkdownLinkBounds(in: chars, openBracketIndex: i + 1) {
                let alt = String(chars[(i + 2)..<bounds.closeBracket])
                    .trimmingCharacters(in: .whitespaces)
                if !alt.isEmpty {
                    buffer.append(alt)
                }
                i = bounds.closeParen + 1
                continue
            }

            // 4. Link [label](url) -> styled label
            if ch == "[", let bounds = findMarkdownLinkBounds(in: chars, openBracketIndex: i) {
                flushBuffer()
                let labelChars = Array(chars[(i + 1)..<bounds.closeBracket])
                appendInlineMarkdown(labelChars, into: &output, styles: styles, activeKind: activeKind)
                i = bounds.closeParen + 1
                continue
            }

            // 5. Bold + italic (***...*** or ___...___)
            if i + 3 < len,
               (matchesTriple(chars, at: i, marker: "*")
                || (matchesTriple(chars, at: i, marker: "_") && isUnderscoreBoundaryStart(chars, at: i))),
               !chars[i + 3].isWhitespace {
                let marker = chars[i]
                let delim = [marker, marker, marker]
                if let closeIdx = findClosingDelimiter(delim, in: chars, from: i + 3, checkUnderscoreBoundary: marker == "_"),
                   closeIdx > i + 3 {
                    flushBuffer()
                    let inner = Array(chars[(i + 3)..<closeIdx])
                    appendInlineMarkdown(inner, into: &output, styles: styles, activeKind: activeKind.merged(with: .boldItalic))
                    i = closeIdx + 3
                    continue
                }
            }

            // 6. Bold (**...** or __...__)
            if i + 2 < len,
               (matchesDouble(chars, at: i, marker: "*")
                || (matchesDouble(chars, at: i, marker: "_") && isUnderscoreBoundaryStart(chars, at: i))),
               !chars[i + 2].isWhitespace {
                let marker = chars[i]
                let delim = [marker, marker]
                if let closeIdx = findClosingDelimiter(delim, in: chars, from: i + 2, checkUnderscoreBoundary: marker == "_"),
                   closeIdx > i + 2 {
                    flushBuffer()
                    let inner = Array(chars[(i + 2)..<closeIdx])
                    appendInlineMarkdown(inner, into: &output, styles: styles, activeKind: activeKind.merged(with: .bold))
                    i = closeIdx + 2
                    continue
                }
            }

            // 7. Strikethrough (~~...~~)
            if i + 2 < len, matchesDouble(chars, at: i, marker: "~"), !chars[i + 2].isWhitespace {
                if let closeIdx = findClosingDelimiter(["~", "~"], in: chars, from: i + 2, checkUnderscoreBoundary: false),
                   closeIdx > i + 2 {
                    flushBuffer()
                    let inner = Array(chars[(i + 2)..<closeIdx])
                    appendInlineMarkdown(inner, into: &output, styles: styles, activeKind: activeKind.merged(with: .strikethrough))
                    i = closeIdx + 2
                    continue
                }
            }

            // 8. Italic (*...* or _..._)
            if i + 1 < len,
               ((ch == "*" && chars[i + 1] != "*")
                || (ch == "_" && isUnderscoreBoundaryStart(chars, at: i) && chars[i + 1] != "_")),
               !chars[i + 1].isWhitespace {
                if let closeIdx = findClosingSingleMarker(ch, in: chars, from: i + 1, checkUnderscoreBoundary: ch == "_"),
                   closeIdx > i + 1 {
                    flushBuffer()
                    let inner = Array(chars[(i + 1)..<closeIdx])
                    appendInlineMarkdown(inner, into: &output, styles: styles, activeKind: activeKind.merged(with: .italic))
                    i = closeIdx + 1
                    continue
                }
            }

            buffer.append(ch)
            i += 1
        }
        flushBuffer()
    }

    // MARK: - Low-Level Helpers

    private nonisolated static func matches(_ regex: NSRegularExpression, in text: String) -> Bool {
        regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    private nonisolated static func replaceFirst(
        _ regex: NSRegularExpression,
        in text: String,
        with template: String
    ) -> String {
        guard let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range, in: text) else {
            return text
        }
        var copy = text
        copy.replaceSubrange(range, with: template)
        return copy
    }

    private nonisolated static func matchTaskListPrefix(in text: String) -> (checked: Bool, remainder: String)? {
        guard let match = taskListPrefixRegex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              match.numberOfRanges > 1,
              let fullRange = Range(match.range, in: text),
              let checkRange = Range(match.range(at: 1), in: text) else {
            return nil
        }
        let checked = text[checkRange].lowercased() == "x"
        let remainder = String(text[fullRange.upperBound...])
        return (checked, remainder)
    }

    private nonisolated static func matchesTriple(_ chars: [Character], at i: Int, marker: Character) -> Bool {
        i + 2 < chars.count && chars[i] == marker && chars[i + 1] == marker && chars[i + 2] == marker
    }

    private nonisolated static func matchesDouble(_ chars: [Character], at i: Int, marker: Character) -> Bool {
        i + 1 < chars.count && chars[i] == marker && chars[i + 1] == marker
    }

    private nonisolated static func isUnderscoreBoundaryStart(_ chars: [Character], at index: Int) -> Bool {
        index == 0 || !(chars[index - 1].isLetter || chars[index - 1].isNumber)
    }

    private nonisolated static func isUnderscoreBoundaryEnd(_ chars: [Character], endExclusive: Int) -> Bool {
        endExclusive >= chars.count || !(chars[endExclusive].isLetter || chars[endExclusive].isNumber)
    }

    private nonisolated static func findSequence(_ needle: [Character], in chars: [Character], from start: Int) -> Int? {
        let n = needle.count
        guard n > 0, start + n <= chars.count else { return nil }
        for idx in start...(chars.count - n) {
            var matched = true
            for offset in 0..<n where chars[idx + offset] != needle[offset] {
                matched = false
                break
            }
            if matched { return idx }
        }
        return nil
    }

    private nonisolated static func findClosingDelimiter(
        _ delim: [Character],
        in chars: [Character],
        from startIndex: Int,
        checkUnderscoreBoundary: Bool
    ) -> Int? {
        var cursor = startIndex
        while cursor < chars.count {
            guard let candidate = findSequence(delim, in: chars, from: cursor) else { return nil }
            let precededByEscape = candidate > 0 && chars[candidate - 1] == "\\"
            let precededBySpace = candidate > startIndex && chars[candidate - 1].isWhitespace
            let boundaryOk = !checkUnderscoreBoundary || isUnderscoreBoundaryEnd(chars, endExclusive: candidate + delim.count)
            if !precededByEscape && !precededBySpace && boundaryOk {
                return candidate
            }
            cursor = candidate + 1
        }
        return nil
    }

    private nonisolated static func findClosingSingleMarker(
        _ marker: Character,
        in chars: [Character],
        from startIndex: Int,
        checkUnderscoreBoundary: Bool
    ) -> Int? {
        var cursor = startIndex
        while cursor < chars.count {
            guard let candidate = chars[cursor...].firstIndex(of: marker) else { return nil }
            let isDouble = (candidate + 1 < chars.count && chars[candidate + 1] == marker)
                || (candidate > startIndex && chars[candidate - 1] == marker)
            let precededByEscape = candidate > 0 && chars[candidate - 1] == "\\"
            let precededBySpace = candidate > startIndex && chars[candidate - 1].isWhitespace
            let boundaryOk = !checkUnderscoreBoundary || isUnderscoreBoundaryEnd(chars, endExclusive: candidate + 1)
            if !isDouble && !precededByEscape && !precededBySpace && boundaryOk {
                return candidate
            }
            cursor = candidate + 1
        }
        return nil
    }

    private nonisolated static func findMarkdownLinkBounds(
        in chars: [Character],
        openBracketIndex: Int
    ) -> (closeBracket: Int, closeParen: Int)? {
        let len = chars.count
        var i = openBracketIndex + 1
        var bracketDepth = 1
        while i < len && bracketDepth > 0 {
            switch chars[i] {
            case "\\":
                i += 2
            case "[":
                bracketDepth += 1
                i += 1
            case "]":
                bracketDepth -= 1
                if bracketDepth == 0 { break }
                i += 1
            default:
                i += 1
            }
        }
        guard bracketDepth == 0, i + 1 < len, chars[i + 1] == "(" else { return nil }
        let closeBracketIndex = i
        var j = closeBracketIndex + 2
        var parenDepth = 1
        while j < len && parenDepth > 0 {
            switch chars[j] {
            case "\\":
                j += 2
            case "(":
                parenDepth += 1
                j += 1
            case ")":
                parenDepth -= 1
                if parenDepth == 0 {
                    return (closeBracketIndex, j)
                }
                j += 1
            default:
                j += 1
            }
        }
        return nil
    }
}
