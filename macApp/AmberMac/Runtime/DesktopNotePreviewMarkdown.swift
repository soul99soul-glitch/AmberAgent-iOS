import Foundation
#if canImport(SwiftUI)
import SwiftUI
#endif

/// Converts Markdown note content into a clean, compact preview for the "动态" sticky-note wall
/// (bold, italic, inline code, links, headings, blockquotes, lists) without ever leaking raw
/// `**摘要**:`, `###`, `` ` ``, or `[label](url)` markers.
enum DesktopNoteMarkdownPreview {
    private static let escapableChars: Set<Character> = Set("\\*`_[]()~#>")

    struct InlineStyle: Equatable {
        var bold = false
        var italic = false
        var strike = false
        var code = false

        var intent: InlinePresentationIntent {
            var value: InlinePresentationIntent = []
            if bold { value.insert(.stronglyEmphasized) }
            if italic { value.insert(.emphasized) }
            if strike { value.insert(.strikethrough) }
            if code { value.insert(.code) }
            return value
        }
    }

    /// Strips raw Markdown syntax into a clean single-line string for titles and equality checks.
    static func stripSyntax(_ raw: String) -> String {
        let preview = formatAttributed(raw)
        return plainText(preview)
    }

    private static func plainText(_ preview: AttributedString) -> String {
        return String(preview.characters)
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: #"\s{2,}"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    #if canImport(SwiftUI)
    @MainActor final class CardCache {
        private var source: String?
        private var scheme: ColorScheme?
        private var result: (plain: String, styled: AttributedString)?

        func preview(_ body: String, scheme: ColorScheme) -> (plain: String, styled: AttributedString) {
            if source == body, self.scheme == scheme, let result { return result }
            let styled = formatAttributed(body, boldColor: DesktopTheme.ink,
                codeBackground: DesktopTheme.ink.opacity(scheme == .dark ? 0.14 : 0.08))
            let next = (plain: plainText(styled), styled: styled)
            source = body
            self.scheme = scheme
            result = next
            return next
        }
    }

    /// Styled `AttributedString` ready for SwiftUI `Text(...)` inside Focus Postcard and grid cards.
    static func formatAttributed(
        _ raw: String,
        boldColor: Color? = nil,
        codeBackground: Color? = nil
    ) -> AttributedString {
        buildAttributed(raw, applyStyle: { segment, style in
            var container = AttributeContainer()
            let intent = style.intent
            if !intent.isEmpty {
                container.inlinePresentationIntent = intent
            }
            if style.bold, let boldColor {
                container.foregroundColor = boldColor
            }
            if style.code, let codeBackground {
                container.backgroundColor = codeBackground
            }
            var piece = AttributedString(segment)
            piece.mergeAttributes(container)
            return piece
        })
    }
    #else
    static func formatAttributed(_ raw: String) -> AttributedString {
        buildAttributed(raw, applyStyle: { segment, style in
            var container = AttributeContainer()
            let intent = style.intent
            if !intent.isEmpty {
                container.inlinePresentationIntent = intent
            }
            var piece = AttributedString(segment)
            piece.mergeAttributes(container)
            return piece
        })
    }
    #endif

    private static func buildAttributed(
        _ raw: String,
        applyStyle: (String, InlineStyle) -> AttributedString
    ) -> AttributedString {
        guard !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return AttributedString("")
        }

        let normalizedNewlines = raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")

        var cleanedLines: [(text: String, isCode: Bool)] = []
        var inCodeFence = false

        for rawLine in normalizedNewlines.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(rawLine)
            if isFenceLine(line) {
                inCodeFence.toggle()
                continue
            }
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { continue }
            if inCodeFence {
                cleanedLines.append((trimmed, true))
                continue
            }
            if isHorizontalRule(trimmed) { continue }

            var normalized = stripBlockquotePrefix(trimmed)
            if let heading = stripHeading(normalized) {
                normalized = heading
            } else if let taskItem = transformTaskListPrefix(normalized) {
                normalized = taskItem
            } else if let bulletItem = transformBulletListPrefix(normalized) {
                normalized = bulletItem
            }
            if !normalized.isEmpty {
                cleanedLines.append((normalized, false))
            }
        }

        var result = AttributedString()
        for (index, entry) in cleanedLines.enumerated() {
            if index > 0 {
                result.append(AttributedString("\n"))
            }
            if entry.isCode {
                result.append(applyStyle(entry.text, InlineStyle(code: true)))
            } else {
                appendInline(
                    chars: Array(entry.text),
                    start: 0,
                    end: entry.text.count,
                    currentStyle: InlineStyle(),
                    into: &result,
                    applyStyle: applyStyle
                )
            }
        }
        return result
    }

    // MARK: - Block-level line normalizers

    private static func isFenceLine(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        return trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~")
    }

    private static func isHorizontalRule(_ trimmed: String) -> Bool {
        let compact = trimmed.filter { !$0.isWhitespace }
        guard compact.count >= 3, let first = compact.first, first == "-" || first == "*" || first == "_" else {
            return false
        }
        return compact.allSatisfy { $0 == first }
    }

    private static func stripBlockquotePrefix(_ text: String) -> String {
        var result = text
        while result.hasPrefix(">") {
            result.removeFirst()
            result = result.trimmingCharacters(in: .whitespaces)
        }
        return result
    }

    private static func stripHeading(_ text: String) -> String? {
        guard text.hasPrefix("#") else { return nil }
        var idx = text.startIndex
        var count = 0
        while idx < text.endIndex && text[idx] == "#" && count < 6 {
            idx = text.index(after: idx)
            count += 1
        }
        guard count > 0, idx < text.endIndex, text[idx].isWhitespace else { return nil }
        var content = String(text[idx...]).trimmingCharacters(in: .whitespaces)
        while content.hasSuffix("#") {
            let trimmed = content.dropLast()
            if trimmed.isEmpty || trimmed.last?.isWhitespace == true || trimmed.last == "#" {
                content = String(trimmed)
            } else {
                break
            }
        }
        return content.trimmingCharacters(in: .whitespaces)
    }

    private static func transformTaskListPrefix(_ text: String) -> String? {
        let chars = Array(text)
        guard chars.count >= 6,
              (chars[0] == "-" || chars[0] == "*" || chars[0] == "+"),
              chars[1].isWhitespace else { return nil }
        var i = 1
        while i < chars.count && chars[i].isWhitespace { i += 1 }
        guard i + 3 < chars.count,
              chars[i] == "[",
              (chars[i + 1] == " " || chars[i + 1] == "x" || chars[i + 1] == "X"),
              chars[i + 2] == "]",
              chars[i + 3].isWhitespace else { return nil }
        let checked = chars[i + 1] == "x" || chars[i + 1] == "X"
        let remainder = String(chars[(i + 3)...]).trimmingCharacters(in: .whitespaces)
        return (checked ? "✓ " : "○ ") + remainder
    }

    private static func transformBulletListPrefix(_ text: String) -> String? {
        guard let first = text.first, first == "-" || first == "*" || first == "+" else { return nil }
        let rest = text.dropFirst()
        guard rest.first?.isWhitespace == true else { return nil }
        return "• " + rest.trimmingCharacters(in: .whitespaces)
    }

    // MARK: - Inline parser

    private static func appendInline(
        chars: [Character],
        start: Int,
        end: Int,
        currentStyle: InlineStyle,
        into out: inout AttributedString,
        applyStyle: (String, InlineStyle) -> AttributedString
    ) {
        var i = start
        var buffer = ""

        func flushBuffer() {
            guard !buffer.isEmpty else { return }
            out.append(applyStyle(buffer, currentStyle))
            buffer.removeAll(keepingCapacity: true)
        }

        while i < end {
            let ch = chars[i]

            // 1. Escaped punctuation
            if ch == "\\", i + 1 < end, escapableChars.contains(chars[i + 1]) {
                buffer.append(chars[i + 1])
                i += 2
                continue
            }

            // 2. Inline code (`...` or ``...``)
            if ch == "`" {
                var tickCount = 1
                while i + tickCount < end && chars[i + tickCount] == "`" { tickCount += 1 }
                if let close = findRepeat(char: "`", count: tickCount, in: chars, from: i + tickCount, end: end),
                   close > i + tickCount {
                    flushBuffer()
                    let codeText = String(chars[(i + tickCount)..<close]).trimmingCharacters(in: .whitespaces)
                    var codeStyle = currentStyle
                    codeStyle.code = true
                    out.append(applyStyle(codeText, codeStyle))
                    i = close + tickCount
                    continue
                } else {
                    buffer.append(String(repeating: "`", count: tickCount))
                    i += tickCount
                    continue
                }
            }

            // 3. Image ![alt](url) -> alt text
            if ch == "!", i + 1 < end, chars[i + 1] == "[",
               let bounds = findLinkBounds(in: chars, openBracket: i + 1, end: end) {
                let alt = String(chars[(i + 2)..<bounds.closeBracket]).trimmingCharacters(in: .whitespaces)
                if !alt.isEmpty { buffer.append(alt) }
                i = bounds.closeParen + 1
                continue
            }

            // 4. Link [label](url) -> styled label
            if ch == "[", let bounds = findLinkBounds(in: chars, openBracket: i, end: end) {
                flushBuffer()
                appendInline(
                    chars: chars,
                    start: i + 1,
                    end: bounds.closeBracket,
                    currentStyle: currentStyle,
                    into: &out,
                    applyStyle: applyStyle
                )
                i = bounds.closeParen + 1
                continue
            }

            // 5. Bold + italic (***...*** / ___...___)
            if (matches(chars, at: i, end: end, char: "*", count: 3)
                || (matches(chars, at: i, end: end, char: "_", count: 3) && isUnderscoreBoundaryStart(chars, at: i, boundStart: start))),
               i + 3 < end, !chars[i + 3].isWhitespace {
                let marker = chars[i]
                if let close = findClosingDelimiter(chars: chars, char: marker, count: 3, from: i + 3, end: end, checkUnderscoreBoundary: marker == "_") {
                    flushBuffer()
                    var nextStyle = currentStyle
                    nextStyle.bold = true
                    nextStyle.italic = true
                    appendInline(chars: chars, start: i + 3, end: close, currentStyle: nextStyle, into: &out, applyStyle: applyStyle)
                    i = close + 3
                    continue
                }
            }

            // 6. Bold (**...** / __...__)
            if (matches(chars, at: i, end: end, char: "*", count: 2)
                || (matches(chars, at: i, end: end, char: "_", count: 2) && isUnderscoreBoundaryStart(chars, at: i, boundStart: start))),
               i + 2 < end, !chars[i + 2].isWhitespace {
                let marker = chars[i]
                if let close = findClosingDelimiter(chars: chars, char: marker, count: 2, from: i + 2, end: end, checkUnderscoreBoundary: marker == "_") {
                    flushBuffer()
                    var nextStyle = currentStyle
                    nextStyle.bold = true
                    appendInline(chars: chars, start: i + 2, end: close, currentStyle: nextStyle, into: &out, applyStyle: applyStyle)
                    i = close + 2
                    continue
                }
            }

            // 7. Strikethrough (~~...~~)
            if matches(chars, at: i, end: end, char: "~", count: 2),
               i + 2 < end, !chars[i + 2].isWhitespace {
                if let close = findClosingDelimiter(chars: chars, char: "~", count: 2, from: i + 2, end: end, checkUnderscoreBoundary: false) {
                    flushBuffer()
                    var nextStyle = currentStyle
                    nextStyle.strike = true
                    appendInline(chars: chars, start: i + 2, end: close, currentStyle: nextStyle, into: &out, applyStyle: applyStyle)
                    i = close + 2
                    continue
                }
            }

            // 8. Italic (*...* / _..._)
            if ((ch == "*" && i + 1 < end && chars[i + 1] != "*")
                || (ch == "_" && isUnderscoreBoundaryStart(chars, at: i, boundStart: start) && i + 1 < end && chars[i + 1] != "_")),
               !chars[i + 1].isWhitespace {
                if let close = findClosingSingleMarker(chars: chars, marker: ch, from: i + 1, end: end, checkUnderscoreBoundary: ch == "_") {
                    flushBuffer()
                    var nextStyle = currentStyle
                    nextStyle.italic = true
                    appendInline(chars: chars, start: i + 1, end: close, currentStyle: nextStyle, into: &out, applyStyle: applyStyle)
                    i = close + 1
                    continue
                }
            }

            buffer.append(ch)
            i += 1
        }

        flushBuffer()
    }

    private static func matches(_ chars: [Character], at index: Int, end: Int, char: Character, count: Int) -> Bool {
        guard index + count <= end else { return false }
        for offset in 0..<count where chars[index + offset] != char { return false }
        return true
    }

    private static func isUnderscoreBoundaryStart(_ chars: [Character], at index: Int, boundStart: Int) -> Bool {
        index <= boundStart || !(chars[index - 1].isLetter || chars[index - 1].isNumber)
    }

    private static func isUnderscoreBoundaryEnd(_ chars: [Character], endExclusive: Int, boundEnd: Int) -> Bool {
        endExclusive >= boundEnd || !(chars[endExclusive].isLetter || chars[endExclusive].isNumber)
    }

    private static func findRepeat(char: Character, count: Int, in chars: [Character], from start: Int, end: Int) -> Int? {
        var i = start
        while i + count <= end {
            if matches(chars, at: i, end: end, char: char, count: count) { return i }
            i += 1
        }
        return nil
    }

    private static func findClosingDelimiter(
        chars: [Character],
        char: Character,
        count: Int,
        from start: Int,
        end: Int,
        checkUnderscoreBoundary: Bool
    ) -> Int? {
        var cursor = start
        while cursor + count <= end {
            if matches(chars, at: cursor, end: end, char: char, count: count) {
                let precededByEscape = cursor > start && chars[cursor - 1] == "\\"
                let precededBySpace = cursor > start && chars[cursor - 1].isWhitespace
                let boundaryOk = !checkUnderscoreBoundary || isUnderscoreBoundaryEnd(chars, endExclusive: cursor + count, boundEnd: end)
                if cursor > start && !precededByEscape && !precededBySpace && boundaryOk {
                    return cursor
                }
            }
            cursor += 1
        }
        return nil
    }

    private static func findClosingSingleMarker(
        chars: [Character],
        marker: Character,
        from start: Int,
        end: Int,
        checkUnderscoreBoundary: Bool
    ) -> Int? {
        var cursor = start
        while cursor < end {
            if chars[cursor] == marker {
                let isDouble = (cursor + 1 < end && chars[cursor + 1] == marker)
                    || (cursor > start && chars[cursor - 1] == marker)
                let precededByEscape = cursor > start && chars[cursor - 1] == "\\"
                let precededBySpace = cursor > start && chars[cursor - 1].isWhitespace
                let boundaryOk = !checkUnderscoreBoundary || isUnderscoreBoundaryEnd(chars, endExclusive: cursor + 1, boundEnd: end)
                if cursor > start && !isDouble && !precededByEscape && !precededBySpace && boundaryOk {
                    return cursor
                }
            }
            cursor += 1
        }
        return nil
    }

    private static func findLinkBounds(in chars: [Character], openBracket: Int, end: Int) -> (closeBracket: Int, closeParen: Int)? {
        var i = openBracket + 1
        var bracketDepth = 1
        while i < end && bracketDepth > 0 {
            switch chars[i] {
            case "\\": i += 2
            case "[": bracketDepth += 1; i += 1
            case "]":
                bracketDepth -= 1
                if bracketDepth == 0 { break }
                i += 1
            default: i += 1
            }
        }
        guard bracketDepth == 0, i + 1 < end, chars[i + 1] == "(" else { return nil }
        let closeBracket = i
        var j = closeBracket + 2
        var parenDepth = 1
        while j < end && parenDepth > 0 {
            switch chars[j] {
            case "\\": j += 2
            case "(": parenDepth += 1; j += 1
            case ")":
                parenDepth -= 1
                if parenDepth == 0 { return (closeBracket, j) }
                j += 1
            default: j += 1
            }
        }
        return nil
    }
}
