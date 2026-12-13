import Foundation

/// Controls how assistant replies are revealed in the macOS transcript while generating.
enum DesktopReplyDeliveryMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case segmentedBlocks
    case streaming

    static let `default`: Self = .segmentedBlocks

    var id: String { rawValue }

    var title: String {
        switch self {
        case .segmentedBlocks: "分段显示"
        case .streaming: "逐字流式"
        }
    }

    var detail: String {
        switch self {
        case .segmentedBlocks: "按段落、标题、列表项、表格和闭合代码块逐段淡入呈现，避免未完成排版抖动。"
        case .streaming: "随模型输出逐字实时显示。"
        }
    }
}

/// Natural structural boundary committer for macOS segmented reply delivery (aligned with iOS).
///
/// Rules:
/// 1. During streaming (`isStreaming == true`), never commits an incomplete trailing line or unclosed
///    Markdown fence / math block / partial table.
/// 2. Commits at clean structural boundaries:
///    - Top-level blank lines (complete paragraphs, blockquotes, lists, tables)
///    - Closed fenced code blocks (` ``` ` / `~~~`) and display math blocks (`$$`)
///    - Completed ATX headings (`# ...`)
///    - Start of a subsequent list item (committing the preceding item/paragraph cleanly)
///    - Table completion when followed by a blank or non-table line
///    - Explicit `<amber-split/>` bubble boundary lines
/// 3. Monotonic: never retreats behind `previouslyCommittedUTF16Count`.
/// 4. On completion or stop (`isStreaming == false`), flushes 100% of `text` with zero tail loss.
enum DesktopSegmentedMarkdownCommitPolicy {
    /// Determines whether a text block at `blockIndex` within an assistant message's `orderedBlocks`
    /// should flush immediately (bypassing incomplete-line buffering) during segmented streaming.
    ///
    /// Returns `true` when:
    /// - The message is no longer streaming;
    /// - Another block (e.g. a `.tool`, media, or subsequent `.text` round) already follows this text block,
    ///   meaning this round's acknowledgment or progress commentary has finished emitting;
    /// - A tool call is currently running/pending on this turn (even if tool cards are hidden in settings),
    ///   so upfront acknowledgment text emitted before/alongside `tool_calls` shows up immediately instead of
    ///   stalling in the double-newline buffer until the entire task finishes.
    static func shouldFlushTextBlockImmediately(
        isMessageStreaming: Bool,
        blockIndex: Int,
        totalBlockCount: Int,
        hasActiveToolCall: Bool
    ) -> Bool {
        guard isMessageStreaming else { return true }
        if blockIndex + 1 < totalBlockCount { return true }
        if hasActiveToolCall { return true }
        return false
    }

    struct SegmentedCommitDecision: Equatable, Sendable {
        let committedUTF16Count: Int
        let activeGenUIFence: GenUISegmentedFenceFilter.ActiveGenUIFence?
        let hasIsolatedGenUIFence: Bool
    }

    static func evaluate(
        in text: String,
        isStreaming: Bool,
        flushTextImmediately: Bool = false,
        previouslyCommittedUTF16Count: Int = 0
    ) -> SegmentedCommitDecision {
        let totalUTF16 = text.utf16.count
        guard isStreaming else {
            return SegmentedCommitDecision(
                committedUTF16Count: totalUTF16,
                activeGenUIFence: nil,
                hasIsolatedGenUIFence: false
            )
        }
        guard totalUTF16 > 0 else {
            return SegmentedCommitDecision(
                committedUTF16Count: 0,
                activeGenUIFence: nil,
                hasIsolatedGenUIFence: false
            )
        }

        let safePrevious = min(max(0, previouslyCommittedUTF16Count), totalUTF16)

        var fenceMarker: Character?
        var fenceLength = 0
        var activeGenUIFence: GenUISegmentedFenceFilter.ActiveGenUIFence?
        var hasIsolatedGenUIFence = false
        var insideMathBlock = false
        var insideTable = false
        var lastNonBlankContentEnd = text.startIndex
        var hasUncommittedContent = false
        var committedIndex = text.startIndex

        var lineStart = text.startIndex
        while lineStart < text.endIndex {
            var lineContentEnd = lineStart
            while lineContentEnd < text.endIndex, !text[lineContentEnd].isNewline {
                lineContentEnd = text.index(after: lineContentEnd)
            }

            let hasNewline = lineContentEnd < text.endIndex
            guard hasNewline else {
                // Inside an inline-previewable whitelisted GenUI fence (e.g. single-line JSON SVG
                // or task-ui payload), stream the trailing incomplete line live unless it might be
                // the start of the closing fence.
                if let genUI = activeGenUIFence, genUI.streamsInlinePreview, !hasIsolatedGenUIFence {
                    let trailingSlice = text[lineStart..<lineContentEnd]
                    if !GenUISegmentedFenceFilter.trailingLineMayBecomeClosingFence(trailingSlice, marker: genUI.marker) {
                        committedIndex = lineContentEnd
                    }
                    break
                }
                // Even before the trailing line finishes its newline, if it already unambiguously
                // begins a new block (e.g. next list item, heading, code/math fence, or bubble split),
                // the preceding completed line is guaranteed final and can commit cleanly.
                if hasUncommittedContent, fenceMarker == nil, !insideMathBlock, !hasIsolatedGenUIFence {
                    let trailingSlice = text[lineStart..<lineContentEnd]
                    let trailingTrimmed = trimHorizontalWhitespace(trailingSlice)
                    let startsNewBlock = isListItemStart(trailingSlice)
                        || isATXHeading(trailingTrimmed)
                        || GenUISegmentedFenceFilter.parseOpeningFence(trailingSlice) != nil
                        || trailingTrimmed.hasPrefix("$$")
                        || isStandaloneBubbleSplitLine(trailingTrimmed)
                        || (insideTable && !trailingTrimmed.isEmpty && !looksLikeTableLine(trailingTrimmed))
                    if startsNewBlock {
                        committedIndex = lastNonBlankContentEnd
                    }
                }
                break
            }

            // Handle CRLF as a single line break; if a trailing lone CR is at the very end, wait for next delta.
            if text[lineContentEnd] == "\r" {
                let afterCR = text.index(after: lineContentEnd)
                if afterCR == text.endIndex {
                    break
                }
            }

            let lineEnd = text.index(after: lineContentEnd)
            let lineSlice = text[lineStart..<lineContentEnd]
            let trimmed = trimHorizontalWhitespace(lineSlice)

            // 1. Inside an open fenced block.
            if let marker = fenceMarker {
                lastNonBlankContentEnd = lineContentEnd
                hasUncommittedContent = true
                if GenUISegmentedFenceFilter.isClosingFence(lineSlice, marker: marker, minLength: fenceLength) {
                    let closedGenUI = activeGenUIFence
                    fenceMarker = nil
                    fenceLength = 0
                    activeGenUIFence = nil
                    if !insideMathBlock, !hasIsolatedGenUIFence {
                        if let closedGenUI {
                            if closedGenUI.streamsInlinePreview {
                                committedIndex = lineContentEnd
                                hasUncommittedContent = false
                            }
                        } else {
                            committedIndex = lineContentEnd
                            hasUncommittedContent = false
                        }
                    }
                } else if var genUI = activeGenUIFence {
                    genUI.lastCompleteLineEndUTF16 = lineContentEnd.utf16Offset(in: text)
                    activeGenUIFence = genUI
                    if genUI.streamsInlinePreview, !hasIsolatedGenUIFence {
                        committedIndex = lineEnd
                        hasUncommittedContent = false
                    }
                }
                lineStart = lineEnd
                continue
            }

            // 2. Opening fenced block (` ``` ` or `~~~`, 0...3 leading ASCII spaces).
            if !insideMathBlock, let opening = GenUISegmentedFenceFilter.parseOpeningFence(lineSlice) {
                if hasUncommittedContent, !hasIsolatedGenUIFence {
                    committedIndex = lastNonBlankContentEnd
                    hasUncommittedContent = false
                }
                insideTable = false
                fenceMarker = opening.marker
                fenceLength = opening.runLength
                if let tag = opening.genUITag {
                    let genUI = GenUISegmentedFenceFilter.ActiveGenUIFence(
                        tag: tag,
                        marker: opening.marker,
                        runLength: opening.runLength,
                        fenceStartUTF16: lineStart.utf16Offset(in: text),
                        bodyStartUTF16: lineEnd.utf16Offset(in: text),
                        lastCompleteLineEndUTF16: lineEnd.utf16Offset(in: text)
                    )
                    activeGenUIFence = genUI
                    if !hasIsolatedGenUIFence {
                        if genUI.streamsInlinePreview {
                            committedIndex = lineEnd
                            hasUncommittedContent = false
                        } else {
                            hasIsolatedGenUIFence = true
                        }
                    }
                }
                lastNonBlankContentEnd = lineContentEnd
                if activeGenUIFence?.streamsInlinePreview != true {
                    hasUncommittedContent = true
                }
                lineStart = lineEnd
                continue
            }

            // 3. Display math block (`$$`).
            if trimmed.hasPrefix("$$") {
                if !insideMathBlock, hasUncommittedContent, !hasIsolatedGenUIFence {
                    committedIndex = lastNonBlankContentEnd
                    hasUncommittedContent = false
                }
                insideTable = false
                let isSingleLine = trimmed.count >= 4 && trimmed.hasSuffix("$$")
                if !isSingleLine {
                    insideMathBlock.toggle()
                }
                lastNonBlankContentEnd = lineContentEnd
                hasUncommittedContent = true
                if !insideMathBlock, !hasIsolatedGenUIFence {
                    committedIndex = lineContentEnd
                    hasUncommittedContent = false
                }
                lineStart = lineEnd
                continue
            }

            if insideMathBlock {
                lastNonBlankContentEnd = lineContentEnd
                hasUncommittedContent = true
                lineStart = lineEnd
                continue
            }

            // 4. Standalone explicit bubble split marker (`<amber-split/>` / `<amber-split>`).
            if isStandaloneBubbleSplitLine(trimmed) {
                insideTable = false
                if hasUncommittedContent, !hasIsolatedGenUIFence {
                    committedIndex = lastNonBlankContentEnd
                    hasUncommittedContent = false
                }
                lineStart = lineEnd
                continue
            }

            // 5. Top-level blank line commits the preceding block.
            if trimmed.isEmpty {
                insideTable = false
                if hasUncommittedContent, !hasIsolatedGenUIFence {
                    committedIndex = lastNonBlankContentEnd
                    hasUncommittedContent = false
                }
                lineStart = lineEnd
                continue
            }

            // 6. Table rows stay grouped until a blank or non-table line arrives.
            if looksLikeTableLine(trimmed) {
                if !insideTable, hasUncommittedContent, !hasIsolatedGenUIFence {
                    committedIndex = lastNonBlankContentEnd
                    hasUncommittedContent = false
                }
                insideTable = true
                lastNonBlankContentEnd = lineContentEnd
                hasUncommittedContent = true
                lineStart = lineEnd
                continue
            } else if insideTable {
                insideTable = false
                if hasUncommittedContent, !hasIsolatedGenUIFence {
                    committedIndex = lastNonBlankContentEnd
                    hasUncommittedContent = false
                }
            }

            // 7. Completed ATX heading line (`# Title`): standalone block, commits immediately.
            if isATXHeading(trimmed) {
                if hasUncommittedContent, !hasIsolatedGenUIFence {
                    committedIndex = lastNonBlankContentEnd
                }
                lastNonBlankContentEnd = lineContentEnd
                if !hasIsolatedGenUIFence {
                    committedIndex = lineContentEnd
                    hasUncommittedContent = false
                }
                lineStart = lineEnd
                continue
            }

            // 8. Start of a list item commits the preceding paragraph or previous list item.
            if isListItemStart(lineSlice) {
                if hasUncommittedContent, !hasIsolatedGenUIFence {
                    committedIndex = lastNonBlankContentEnd
                }
                lastNonBlankContentEnd = lineContentEnd
                hasUncommittedContent = true
                lineStart = lineEnd
                continue
            }

            // Regular content line: accumulate until a structural boundary completes.
            lastNonBlankContentEnd = lineContentEnd
            hasUncommittedContent = true
            lineStart = lineEnd
        }

        // Even when `flushTextImmediately` is true (e.g. tool call running alongside text),
        // isolate open/non-inline GenUI fences first so raw fence syntax never leaks into prose.
        let computedUTF16: Int
        if flushTextImmediately && !hasIsolatedGenUIFence && activeGenUIFence == nil && fenceMarker == nil {
            computedUTF16 = totalUTF16
        } else {
            computedUTF16 = committedIndex.utf16Offset(in: text)
        }
        return SegmentedCommitDecision(
            committedUTF16Count: max(safePrevious, computedUTF16),
            activeGenUIFence: activeGenUIFence,
            hasIsolatedGenUIFence: hasIsolatedGenUIFence
        )
    }

    static func committedUTF16Count(
        in text: String,
        isStreaming: Bool,
        previouslyCommittedUTF16Count: Int = 0
    ) -> Int {
        evaluate(
            in: text,
            isStreaming: isStreaming,
            flushTextImmediately: false,
            previouslyCommittedUTF16Count: previouslyCommittedUTF16Count
        ).committedUTF16Count
    }

    static func committedPrefix(
        in text: String,
        isStreaming: Bool,
        previouslyCommittedUTF16Count: Int = 0
    ) -> String {
        let count = committedUTF16Count(
            in: text,
            isStreaming: isStreaming,
            previouslyCommittedUTF16Count: previouslyCommittedUTF16Count
        )
        return slicedPrefix(of: text, utf16Count: count)
    }

    static func slicedPrefix(of text: String, utf16Count: Int) -> String {
        let totalUTF16 = text.utf16.count
        guard utf16Count > 0 else { return "" }
        guard utf16Count < totalUTF16 else { return text }
        let rawIndex = String.Index(utf16Offset: utf16Count, in: text)
        let alignedIndex = rawIndex < text.endIndex
            ? text.rangeOfComposedCharacterSequence(at: rawIndex).lowerBound
            : text.endIndex
        return String(text[..<alignedIndex])
    }

    // MARK: - Private Line Classifiers

    private static func trimHorizontalWhitespace(_ slice: Substring) -> Substring {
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

    private static func isStandaloneBubbleSplitLine(_ trimmed: Substring) -> Bool {
        guard trimmed.count >= 13, trimmed.first == "<", trimmed.last == ">" else { return false }
        var inner = trimmed.dropFirst().dropLast()
        inner = trimHorizontalWhitespace(inner)
        if inner.last == "/" {
            inner = trimHorizontalWhitespace(inner.dropLast())
        }
        return inner.caseInsensitiveCompare("amber-split") == .orderedSame
    }

    private static func isATXHeading(_ trimmed: Substring) -> Bool {
        guard trimmed.first == "#" else { return false }
        let hashes = trimmed.prefix(while: { $0 == "#" }).count
        guard (1...6).contains(hashes) else { return false }
        let rest = trimmed.dropFirst(hashes)
        guard let next = rest.first, next == " " || next == "\t" else { return false }
        return !trimHorizontalWhitespace(rest).isEmpty
    }

    private static func isListItemStart(_ line: Substring) -> Bool {
        let trimmed = trimHorizontalWhitespace(line)
        guard !trimmed.isEmpty else { return false }
        if let first = trimmed.first, first == "-" || first == "*" || first == "+" {
            let rest = trimmed.dropFirst()
            guard let second = rest.first, second == " " || second == "\t" else { return false }
            // Avoid matching horizontal rules like `- - -` or `* * *`.
            let content = trimHorizontalWhitespace(rest)
            return !content.isEmpty && !content.allSatisfy({ $0 == first || $0 == " " || $0 == "\t" })
        }
        // Ordered list: `1. item` or `1) item`
        var idx = trimmed.startIndex
        var digits = 0
        while idx < trimmed.endIndex, trimmed[idx].isASCII, trimmed[idx].isNumber, digits < 9 {
            idx = trimmed.index(after: idx)
            digits += 1
        }
        guard digits > 0, idx < trimmed.endIndex else { return false }
        let delim = trimmed[idx]
        guard delim == "." || delim == ")" else { return false }
        let afterDelim = trimmed.index(after: idx)
        guard afterDelim < trimmed.endIndex, trimmed[afterDelim] == " " || trimmed[afterDelim] == "\t" else {
            return false
        }
        return true
    }

    private static func looksLikeTableLine(_ trimmed: Substring) -> Bool {
        guard trimmed.contains("|") else { return false }
        if trimmed.hasPrefix("|") || trimmed.hasSuffix("|") {
            return true
        }
        // Pipe separator line without outer pipes, e.g. `--- | ---`
        let allowed: Set<Character> = ["|", "-", ":", " ", "\t"]
        return trimmed.contains("-") && trimmed.allSatisfy { allowed.contains($0) }
    }
}

/// Concise presentation helpers for the two-row desktop composer footer.
enum DesktopComposerModelPresentation {
    /// Formats a model display name concisely for the composer footer while keeping the full ID in tooltips.
    /// - If the user configured a custom name (`model.name`), keeps it as-is.
    /// - If the display name is a slash-namespaced router ID (e.g. `mify/easyrouter/gemini-4-neon`),
    ///   displays the trailing segment (`gemini-4-neon`) so the bottom bar stays clean and legible.
    static func compactDisplayName(for model: DesktopModelConfiguration?) -> String {
        guard let model else { return "选择模型" }
        let custom = model.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !custom.isEmpty { return custom }
        return compactModelIdentifier(model.modelID)
    }

    static func compactModelIdentifier(_ rawID: String) -> String {
        let trimmed = rawID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "选择模型" }
        if let lastSegment = trimmed.split(separator: "/").last, !lastSegment.isEmpty {
            return String(lastSegment)
        }
        return trimmed
    }

    /// Concise label for the composer thinking-level button (e.g. `High`, `Medium`, `Off`).
    static func compactThinkingLabel(for level: DesktopReasoningLevel) -> String {
        switch level {
        case .off: "Off"
        case .auto: "Auto"
        case .low: "Low"
        case .medium: "Medium"
        case .high: "High"
        case .xhigh: "XHigh"
        case .max: "Max"
        }
    }

    /// Number of lit bars (0...4) for the miniature signal-bar indicator beside the thinking level.
    static func thinkingSignalBars(for level: DesktopReasoningLevel) -> Int {
        switch level {
        case .off: 0
        case .low: 1
        case .auto, .medium: 2
        case .high: 3
        case .xhigh, .max: 4
        }
    }
}
