import SwiftUI
import Shared
import SwiftStreamingMarkdown

struct ChatStreamingMarkdownFenceState: Sendable {
    private struct Fence: Sendable {
        let marker: Character
        let runLength: Int
    }

    private var activeFence: Fence?

    var isInsideFence: Bool { activeFence != nil }

    mutating func consumesCodeLine<S: StringProtocol>(_ line: S) -> Bool {
        let trimmed = Self.trimmedWhitespaceAndNewlines(line)
        if let activeFence {
            let runLength = trimmed.prefix { $0 == activeFence.marker }.count
            // A shorter run or a line with an info string remains code content.
            if runLength >= activeFence.runLength,
               trimmed.dropFirst(runLength).allSatisfy(\.isWhitespace) {
                self.activeFence = nil
            }
            return true
        }

        guard let marker = trimmed.first, marker == "`" || marker == "~" else { return false }
        let runLength = trimmed.prefix { $0 == marker }.count
        guard runLength >= 3 else { return false }
        activeFence = Fence(marker: marker, runLength: runLength)
        return true
    }

    private static func trimmedWhitespaceAndNewlines<S: StringProtocol>(_ line: S) -> S.SubSequence {
        var start = line.startIndex
        let end = line.endIndex
        while start < end, line[start].isWhitespace || line[start].isNewline {
            start = line.index(after: start)
        }
        var sliceEnd = end
        while sliceEnd > start {
            let prev = line.index(before: sliceEnd)
            let ch = line[prev]
            guard ch.isWhitespace || ch.isNewline else { break }
            sliceEnd = prev
        }
        return line[start..<sliceEnd]
    }
}

/// Persistent prefix-offset cache for `ChatStreamingMarkdownBlockParser`, allowing
/// growing trailing tables and long multi-table documents to split only the newly
/// appended suffix instead of rescanning from byte 0 on every delta.
struct ChatStreamingMarkdownIncrementalParseState: Sendable {
    struct ActiveTableState: Sendable {
        let blockID: String
        let tableID: String
        let columnCount: Int
        let leadingPipe: Bool
        var committedRenderedMarkdown: String
        var committedLineCount: Int
        var nextRowUTF8Offset: Int
    }

    var prefixBlocks: [ChatStreamingMarkdownBlock] = []
    var tailBlockOrdinal: Int = 0
    var tailStartLineIndex: Int = 0
    var tailStartUTF8Offset: Int = 0
    var prefixSource: String = ""
    var activeTable: ActiveTableState?
}

struct ChatStreamingMarkdownIncrementalParseOutput: Sendable {
    let blocks: [ChatStreamingMarkdownBlock]
    let nextState: ChatStreamingMarkdownIncrementalParseState
    let preservedPrefixCount: Int
}

enum ChatStreamingMarkdownBlockParser {
    static func containsTable(in text: String) -> Bool {
        let lines = text.components(separatedBy: .newlines)
        guard lines.count >= 2 else { return false }
        var fenceState = ChatStreamingMarkdownFenceState()

        for index in 0..<(lines.count - 1) {
            let line = lines[index]
            if fenceState.consumesCodeLine(line) { continue }
            let headers = splitTableCells(line)
            if headers.count >= 2,
               isDelimiterLine(lines[index + 1], expectedCount: headers.count) {
                return true
            }
        }
        return false
    }

    static func startsWithTable(in text: String) -> Bool {
        let firstLines = text.split(separator: "\n", maxSplits: 2, omittingEmptySubsequences: false)
        guard firstLines.count >= 2 else { return false }
        let headers = splitTableCells(String(firstLines[0]))
        return headers.count >= 2 &&
            isDelimiterLine(String(firstLines[1]), expectedCount: headers.count)
    }

    static func blocks(
        in text: String,
        includeTrailingPartialTableRow: Bool = true,
        includeParsedTableCells: Bool = false
    ) -> [ChatStreamingMarkdownBlock] {
        parseBlocks(
            in: text,
            includeTrailingPartialTableRow: includeTrailingPartialTableRow,
            includeParsedTableCells: includeParsedTableCells
        )
    }

    /// Incrementally parses `text` reusing all settled prefix blocks and committed rows
    /// of a growing trailing table when `text` is an append-only extension of `state`.
    /// Falls back seamlessly to full parsing when CR/non-LF line endings or mid-document
    /// edits are detected.
    static func parseIncremental(
        in text: String,
        includeTrailingPartialTableRow: Bool,
        state previousState: ChatStreamingMarkdownIncrementalParseState
    ) -> ChatStreamingMarkdownIncrementalParseOutput {
        // Fast path 1: growing trailing table whose committed rows are an exact prefix.
        if let existingActive = previousState.activeTable,
           existingActive.nextRowUTF8Offset > 0,
           text.utf8.count >= existingActive.nextRowUTF8Offset,
           ChatStreamingSourcePrefix.matches(
            previousState.prefixSource,
            in: text,
            count: existingActive.nextRowUTF8Offset
           ) {
            let utf8 = text.utf8
            let startIdx = utf8.index(utf8.startIndex, offsetBy: existingActive.nextRowUTF8Offset)
            let suffix = text[startIdx...]
            if !suffix.utf8.contains(0x0D) {
                var state = previousState
                // Detach activeTable from `state` so `committedRenderedMarkdown.append`
                // mutates in place without triggering a full-table CoW string copy.
                var activeTable = state.activeTable!
                state.activeTable = nil
                if let fastTableOutput = advanceActiveTable(
                    fullText: text,
                    suffix: suffix,
                    includeTrailingPartialTableRow: includeTrailingPartialTableRow,
                    state: &state,
                    activeTable: &activeTable
                ) {
                    return fastTableOutput
                }
                // Table terminated and was moved into `state.prefixBlocks`; fall through
                // to Fast path 2 to parse only the new trailing text/tables after it,
                // preserving only the count of prefix blocks already frozen before this delta.
                return parseFromTailOffset(
                    in: text,
                    includeTrailingPartialTableRow: includeTrailingPartialTableRow,
                    state: state,
                    previouslyFrozenPrefixCount: previousState.prefixBlocks.count
                )
            }
        }

        // Fast path 2: settled prefix blocks remain intact; parse only from tailStartUTF8Offset.
        if previousState.tailStartUTF8Offset > 0,
           text.utf8.count >= previousState.tailStartUTF8Offset,
           ChatStreamingSourcePrefix.matches(
            previousState.prefixSource,
            in: text,
            count: previousState.tailStartUTF8Offset
           ) {
            let utf8 = text.utf8
            let startIdx = utf8.index(utf8.startIndex, offsetBy: previousState.tailStartUTF8Offset)
            let tailSlice = text[startIdx...]
            if !tailSlice.utf8.contains(0x0D) {
                return parseFromTailOffset(
                    in: text,
                    includeTrailingPartialTableRow: includeTrailingPartialTableRow,
                    state: previousState
                )
            }
        }

        // Cold start or non-append edit: full parse + capture incremental state for future deltas.
        return parseFullWithState(
            in: text,
            includeTrailingPartialTableRow: includeTrailingPartialTableRow
        )
    }

    /// Consumes newly appended lines for an active trailing table in O(Δ new lines).
    /// Returns `nil` if the table has terminated and needs tail continuation parsing.
    private static func advanceActiveTable(
        fullText: String,
        suffix: Substring,
        includeTrailingPartialTableRow: Bool,
        state: inout ChatStreamingMarkdownIncrementalParseState,
        activeTable: inout ChatStreamingMarkdownIncrementalParseState.ActiveTableState
    ) -> ChatStreamingMarkdownIncrementalParseOutput? {
        let sourceEndsWithNewline = fullText.hasSuffix("\n")
        let utf8 = fullText.utf8
        var cursor = suffix.startIndex
        var currentUTF8Offset = activeTable.nextRowUTF8Offset
        let endIdx = suffix.endIndex

        while cursor < endIdx {
            // Find next '\n' in UTF-8.
            var lineEnd = cursor
            var lineBytes = 0
            while lineEnd < endIdx && utf8[lineEnd] != 0x0A {
                lineEnd = utf8.index(after: lineEnd)
                lineBytes += 1
            }
            let hasNewline = lineEnd < endIdx
            let lineStr = String(fullText[cursor..<lineEnd])
            let trimmed = lineStr.trimmingCharacters(in: .whitespacesAndNewlines)
            let isTrailingPartialLine = !includeTrailingPartialTableRow && !sourceEndsWithNewline && !hasNewline
            let canBeNoLeadingPipePartialRow = isTrailingPartialLine && !activeTable.leadingPipe

            let continuesTable = !trimmed.isEmpty
                && (lineStr.contains("|") || canBeNoLeadingPipePartialRow)
                && !isDelimiterLine(lineStr, expectedCount: activeTable.columnCount)

            if !continuesTable {
                // Table ended before this line: freeze completed table into prefixBlocks.
                let finishedTable = ChatStreamingMarkdownTable(
                    id: activeTable.tableID,
                    markdown: activeTable.committedRenderedMarkdown,
                    headers: [],
                    rows: []
                )
                state.prefixBlocks.append(ChatStreamingMarkdownBlock(
                    id: activeTable.blockID,
                    kind: .table(finishedTable)
                ))
                state.tailBlockOrdinal += 1
                state.tailStartLineIndex += activeTable.committedLineCount
                state.tailStartUTF8Offset = currentUTF8Offset
                state.prefixSource = fullText
                state.activeTable = nil
                return nil
            }

            if hasNewline {
                let rendered = renderedRowLine(
                    lineStr,
                    columnCount: activeTable.columnCount,
                    leadingPipe: activeTable.leadingPipe
                )
                activeTable.committedRenderedMarkdown.append("\n")
                activeTable.committedRenderedMarkdown.append(rendered)
                activeTable.committedLineCount += 1
                currentUTF8Offset += lineBytes + 1
                activeTable.nextRowUTF8Offset = currentUTF8Offset
                cursor = utf8.index(after: lineEnd)
                continue
            }

            // Final line without trailing '\n'.
            var effectiveMarkdown = activeTable.committedRenderedMarkdown
            if isTrailingPartialLine {
                if lineStr.contains("|") {
                    effectiveMarkdown.append("\n")
                    effectiveMarkdown.append(
                        renderedRowLine(
                            lineStr,
                            columnCount: activeTable.columnCount,
                            leadingPipe: activeTable.leadingPipe
                        )
                    )
                }
            } else {
                effectiveMarkdown.append("\n")
                effectiveMarkdown.append(
                    renderedRowLine(
                        lineStr,
                        columnCount: activeTable.columnCount,
                        leadingPipe: activeTable.leadingPipe
                    )
                )
            }

            state.activeTable = activeTable
            state.prefixSource = fullText
            var blocks = state.prefixBlocks
            blocks.append(ChatStreamingMarkdownBlock(
                id: activeTable.blockID,
                kind: .table(ChatStreamingMarkdownTable(
                    id: activeTable.tableID,
                    markdown: effectiveMarkdown,
                    headers: [],
                    rows: []
                ))
            ))
            return ChatStreamingMarkdownIncrementalParseOutput(
                blocks: blocks,
                nextState: state,
                preservedPrefixCount: state.prefixBlocks.count
            )
        }

        // Suffix ended cleanly on a newline inside the active table.
        state.activeTable = activeTable
        state.prefixSource = fullText
        var blocks = state.prefixBlocks
        blocks.append(ChatStreamingMarkdownBlock(
            id: activeTable.blockID,
            kind: .table(ChatStreamingMarkdownTable(
                id: activeTable.tableID,
                markdown: activeTable.committedRenderedMarkdown,
                headers: [],
                rows: []
            ))
        ))
        return ChatStreamingMarkdownIncrementalParseOutput(
            blocks: blocks,
            nextState: state,
            preservedPrefixCount: state.prefixBlocks.count
        )
    }

    private static func parseFromTailOffset(
        in fullText: String,
        includeTrailingPartialTableRow: Bool,
        state previousState: ChatStreamingMarkdownIncrementalParseState,
        previouslyFrozenPrefixCount: Int? = nil
    ) -> ChatStreamingMarkdownIncrementalParseOutput {
        let utf8 = fullText.utf8
        let startIdx = utf8.index(utf8.startIndex, offsetBy: previousState.tailStartUTF8Offset)
        let tailSlice = fullText[startIdx...]
        let parsed = parseLinesWithMetadata(
            slice: tailSlice,
            fullSource: fullText,
            baseUTF8Offset: previousState.tailStartUTF8Offset,
            startingBlockOrdinal: previousState.tailBlockOrdinal,
            startingLineIndex: previousState.tailStartLineIndex,
            sourceEndsWithNewline: fullText.hasSuffix("\n"),
            includeTrailingPartialTableRow: includeTrailingPartialTableRow
        )

        let combinedBlocks = previousState.prefixBlocks + parsed.blocks
        let nextState = buildNextState(
            prefixBlocks: previousState.prefixBlocks,
            tailResult: parsed,
            fullSource: fullText
        )
        return ChatStreamingMarkdownIncrementalParseOutput(
            blocks: combinedBlocks,
            nextState: nextState,
            preservedPrefixCount: previouslyFrozenPrefixCount ?? previousState.prefixBlocks.count
        )
    }

    private static func parseFullWithState(
        in fullText: String,
        includeTrailingPartialTableRow: Bool
    ) -> ChatStreamingMarkdownIncrementalParseOutput {
        if fullText.utf8.contains(0x0D) || containsNonASCIINewline(in: fullText) {
            let blocks = parseBlocks(
                in: fullText,
                includeTrailingPartialTableRow: includeTrailingPartialTableRow,
                includeParsedTableCells: false
            )
            return ChatStreamingMarkdownIncrementalParseOutput(
                blocks: blocks,
                nextState: ChatStreamingMarkdownIncrementalParseState(),
                preservedPrefixCount: 0
            )
        }
        let parsed = parseLinesWithMetadata(
            slice: fullText[...],
            fullSource: fullText,
            baseUTF8Offset: 0,
            startingBlockOrdinal: 0,
            startingLineIndex: 0,
            sourceEndsWithNewline: fullText.hasSuffix("\n"),
            includeTrailingPartialTableRow: includeTrailingPartialTableRow
        )
        let nextState = buildNextState(
            prefixBlocks: [],
            tailResult: parsed,
            fullSource: fullText
        )
        return ChatStreamingMarkdownIncrementalParseOutput(
            blocks: parsed.blocks,
            nextState: nextState,
            preservedPrefixCount: 0
        )
    }

    private struct ParsedSegmentMetadata {
        let blocks: [ChatStreamingMarkdownBlock]
        let blockStartLineIndices: [Int]
        let blockStartUTF8Offsets: [Int]
        let trailingTableState: ChatStreamingMarkdownIncrementalParseState.ActiveTableState?
    }

    private static func buildNextState(
        prefixBlocks: [ChatStreamingMarkdownBlock],
        tailResult: ParsedSegmentMetadata,
        fullSource: String
    ) -> ChatStreamingMarkdownIncrementalParseState {
        guard !tailResult.blocks.isEmpty else {
            return ChatStreamingMarkdownIncrementalParseState(
                prefixBlocks: prefixBlocks,
                tailBlockOrdinal: prefixBlocks.count,
                tailStartLineIndex: tailResult.blockStartLineIndices.first ?? 0,
                tailStartUTF8Offset: tailResult.blockStartUTF8Offsets.first ?? fullSource.utf8.count,
                prefixSource: fullSource,
                activeTable: nil
            )
        }
        let settledTailCount = tailResult.blocks.count - 1
        var nextPrefix = prefixBlocks
        if settledTailCount > 0 {
            nextPrefix.append(contentsOf: tailResult.blocks.prefix(settledTailCount))
        }
        let tailIdx = tailResult.blocks.count - 1
        let tailOffset = tailResult.blockStartUTF8Offsets[tailIdx]
        let tailLine = tailResult.blockStartLineIndices[tailIdx]

        // Only freeze a prefix boundary when the boundary sits cleanly at 0 or right after '\n'.
        let isCleanBoundary: Bool
        if tailOffset == 0 {
            isCleanBoundary = true
        } else if tailOffset > 0 && tailOffset <= fullSource.utf8.count {
            let utf8 = fullSource.utf8
            let idx = utf8.index(utf8.startIndex, offsetBy: tailOffset)
            isCleanBoundary = utf8[utf8.index(before: idx)] == 0x0A
        } else {
            isCleanBoundary = false
        }

        guard isCleanBoundary else {
            return ChatStreamingMarkdownIncrementalParseState()
        }

        return ChatStreamingMarkdownIncrementalParseState(
            prefixBlocks: nextPrefix,
            tailBlockOrdinal: nextPrefix.count,
            tailStartLineIndex: tailLine,
            tailStartUTF8Offset: tailOffset,
            prefixSource: fullSource,
            activeTable: tailResult.trailingTableState
        )
    }

    private static func containsNonASCIINewline(in text: String) -> Bool {
        // Check for Unicode newline characters that `CharacterSet.newlines` splits on
        // (U+0085 NEL, U+2028 LS, U+2029 PS, U+000B VT, U+000C FF).
        return text.utf8.withContiguousStorageIfAvailable { buf -> Bool in
            var i = 0
            let n = buf.count
            while i < n {
                let b = buf[i]
                if b == 0x0B || b == 0x0C { return true }
                if b == 0xC2 && i + 1 < n && buf[i + 1] == 0x85 { return true }
                if b == 0xE2 && i + 2 < n && buf[i + 1] == 0x80 && (buf[i + 2] == 0xA8 || buf[i + 2] == 0xA9) {
                    return true
                }
                i += 1
            }
            return false
        } ?? true
    }

    private static func parseLinesWithMetadata(
        slice: Substring,
        fullSource: String,
        baseUTF8Offset: Int,
        startingBlockOrdinal: Int,
        startingLineIndex: Int,
        sourceEndsWithNewline: Bool,
        includeTrailingPartialTableRow: Bool
    ) -> ParsedSegmentMetadata {
        // Split LF-only slice into zero-copy line ranges + UTF-8 offsets.
        var lines: [String] = []
        var lineStartOffsets: [Int] = []
        var lineEndWithNewlineOffsets: [Int] = []

        let utf8 = fullSource.utf8
        var cursor = slice.startIndex
        let endIdx = slice.endIndex
        var offset = baseUTF8Offset

        while true {
            lineStartOffsets.append(offset)
            var lineEnd = cursor
            var lineLen = 0
            while lineEnd < endIdx && utf8[lineEnd] != 0x0A {
                lineEnd = utf8.index(after: lineEnd)
                lineLen += 1
            }
            lines.append(String(fullSource[cursor..<lineEnd]))
            if lineEnd < endIdx {
                offset += lineLen + 1
                lineEndWithNewlineOffsets.append(offset)
                cursor = utf8.index(after: lineEnd)
            } else {
                offset += lineLen
                lineEndWithNewlineOffsets.append(offset)
                break
            }
        }

        var blocks: [ChatStreamingMarkdownBlock] = []
        var blockStartLines: [Int] = []
        var blockStartOffsets: [Int] = []
        var trailingTableState: ChatStreamingMarkdownIncrementalParseState.ActiveTableState?
        var textStart = 0
        var index = 0
        var blockOrdinal = startingBlockOrdinal
        var fenceState = ChatStreamingMarkdownFenceState()

        func flushText(until end: Int) {
            guard textStart < end else { return }
            let content = lines[textStart..<end].joined(separator: "\n")
            guard !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                textStart = end
                return
            }
            blocks.append(ChatStreamingMarkdownBlock(
                id: "text-\(blockOrdinal)",
                kind: .text(content)
            ))
            blockStartLines.append(startingLineIndex + textStart)
            blockStartOffsets.append(lineStartOffsets[textStart])
            blockOrdinal += 1
            textStart = end
            trailingTableState = nil
        }

        while index < lines.count {
            let line = lines[index]
            if fenceState.consumesCodeLine(line) {
                index += 1
                continue
            }

            if index + 1 < lines.count,
               let parsedTable = parseTableWithOffset(
                lines: lines,
                start: index,
                startingLineIndex: startingLineIndex,
                lineEndWithNewlineOffsets: lineEndWithNewlineOffsets,
                sourceEndsWithNewline: sourceEndsWithNewline,
                includeTrailingPartialTableRow: includeTrailingPartialTableRow
               ) {
                flushText(until: index)
                let blockID = "table-\(blockOrdinal)"
                blocks.append(ChatStreamingMarkdownBlock(
                    id: blockID,
                    kind: .table(parsedTable.table)
                ))
                blockStartLines.append(startingLineIndex + index)
                blockStartOffsets.append(lineStartOffsets[index])
                blockOrdinal += 1
                index += parsedTable.consumedLineCount
                textStart = index

                if index == lines.count {
                    // This table reaches the very end of the document — capture active table state!
                    trailingTableState = ChatStreamingMarkdownIncrementalParseState.ActiveTableState(
                        blockID: blockID,
                        tableID: parsedTable.table.id,
                        columnCount: parsedTable.columnCount,
                        leadingPipe: parsedTable.leadingPipe,
                        committedRenderedMarkdown: parsedTable.committedRenderedMarkdown,
                        committedLineCount: parsedTable.committedLineCount,
                        nextRowUTF8Offset: parsedTable.nextRowUTF8Offset
                    )
                } else {
                    trailingTableState = nil
                }
                continue
            }

            index += 1
        }

        flushText(until: lines.count)
        return ParsedSegmentMetadata(
            blocks: blocks,
            blockStartLineIndices: blockStartLines,
            blockStartUTF8Offsets: blockStartOffsets,
            trailingTableState: trailingTableState
        )
    }

    private struct ParsedTableWithOffset {
        let table: ChatStreamingMarkdownTable
        let consumedLineCount: Int
        let columnCount: Int
        let leadingPipe: Bool
        let committedRenderedMarkdown: String
        let committedLineCount: Int
        let nextRowUTF8Offset: Int
    }

    private static func parseTableWithOffset(
        lines: [String],
        start: Int,
        startingLineIndex: Int,
        lineEndWithNewlineOffsets: [Int],
        sourceEndsWithNewline: Bool,
        includeTrailingPartialTableRow: Bool
    ) -> ParsedTableWithOffset? {
        guard start + 1 < lines.count,
              lines[start].utf8.contains(UInt8(ascii: "|")),
              lines[start + 1].utf8.contains(UInt8(ascii: "-")) else { return nil }
        let headers = splitTableCells(lines[start])
        guard headers.count >= 2, isDelimiterLine(lines[start + 1], expectedCount: headers.count) else {
            return nil
        }

        var committedLines: [String] = [lines[start], lines[start + 1]]
        var renderedLines: [String] = [lines[start], lines[start + 1]]
        var index = start + 2
        let headerUsesLeadingPipe = lines[start]
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .hasPrefix("|")
        // Track the last newline-terminated line belonging to this table.
        let delimiterLineIndex = start + 1
        var lastCommittedLineIndex = delimiterLineIndex
        var hasTrailingNonNewlineLine = false

        while index < lines.count {
            let line = lines[index]
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            let isLastLineWithoutNewline = !sourceEndsWithNewline && index == lines.count - 1
            let isTrailingPartialLine = !includeTrailingPartialTableRow && isLastLineWithoutNewline
            let canBeNoLeadingPipePartialRow = isTrailingPartialLine && !headerUsesLeadingPipe
            guard !trimmed.isEmpty,
                  line.contains("|") || canBeNoLeadingPipePartialRow,
                  !isDelimiterLine(line, expectedCount: headers.count) else {
                break
            }
            if isTrailingPartialLine {
                hasTrailingNonNewlineLine = true
                if line.contains("|") {
                    renderedLines.append(
                        renderedRowLine(line, columnCount: headers.count, leadingPipe: headerUsesLeadingPipe)
                    )
                }
                index += 1
                break
            }
            let rendered = renderedRowLine(line, columnCount: headers.count, leadingPipe: headerUsesLeadingPipe)
            renderedLines.append(rendered)
            if isLastLineWithoutNewline {
                hasTrailingNonNewlineLine = true
            } else {
                committedLines.append(rendered)
                lastCommittedLineIndex = index
            }
            index += 1
        }
        let consumedLineCount = index - start
        let committedMarkdown = hasTrailingNonNewlineLine
            ? committedLines.joined(separator: "\n")
            : renderedLines.joined(separator: "\n")
        let fullMarkdown = hasTrailingNonNewlineLine
            ? renderedLines.joined(separator: "\n")
            : committedMarkdown

        // Only allow active table continuation if the delimiter itself was newline-terminated.
        let delimiterHasNewline = (delimiterLineIndex < lines.count - 1) || sourceEndsWithNewline
        let nextOffset = delimiterHasNewline ? lineEndWithNewlineOffsets[lastCommittedLineIndex] : 0

        return ParsedTableWithOffset(
            table: ChatStreamingMarkdownTable(
                id: "table-\(startingLineIndex + start)",
                markdown: fullMarkdown,
                headers: [],
                rows: []
            ),
            consumedLineCount: consumedLineCount,
            columnCount: headers.count,
            leadingPipe: headerUsesLeadingPipe,
            committedRenderedMarkdown: committedMarkdown,
            committedLineCount: committedLines.count,
            nextRowUTF8Offset: nextOffset
        )
    }

    private static func parseBlocks(
        in text: String,
        includeTrailingPartialTableRow: Bool,
        includeParsedTableCells: Bool
    ) -> [ChatStreamingMarkdownBlock] {
        let lines = text.components(separatedBy: .newlines)
        var blocks: [ChatStreamingMarkdownBlock] = []
        var textStart = 0
        var index = 0
        var blockOrdinal = 0
        var fenceState = ChatStreamingMarkdownFenceState()

        func flushText(until end: Int) {
            guard textStart < end else { return }
            let content = lines[textStart..<end].joined(separator: "\n")
            guard !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                textStart = end
                return
            }
            blocks.append(ChatStreamingMarkdownBlock(
                id: "text-\(blockOrdinal)",
                kind: .text(content)
            ))
            blockOrdinal += 1
            textStart = end
        }

        while index < lines.count {
            let line = lines[index]
            if fenceState.consumesCodeLine(line) {
                index += 1
                continue
            }

            if index + 1 < lines.count,
               let parsedTable = parseTable(
                lines: lines,
                start: index,
                sourceEndsWithNewline: text.hasSuffix("\n"),
                includeTrailingPartialTableRow: includeTrailingPartialTableRow,
                includeParsedTableCells: includeParsedTableCells
               ) {
                flushText(until: index)
                blocks.append(ChatStreamingMarkdownBlock(
                    id: "table-\(blockOrdinal)",
                    kind: .table(parsedTable.table)
                ))
                blockOrdinal += 1
                index += parsedTable.consumedLineCount
                textStart = index
                continue
            }

            index += 1
        }

        flushText(until: lines.count)
        return blocks
    }

    private static func parseTable(
        lines: [String],
        start: Int,
        sourceEndsWithNewline: Bool,
        includeTrailingPartialTableRow: Bool,
        includeParsedTableCells: Bool
    ) -> ChatStreamingMarkdownParsedTable? {
        guard start + 1 < lines.count,
              lines[start].utf8.contains(UInt8(ascii: "|")),
              lines[start + 1].utf8.contains(UInt8(ascii: "-")) else { return nil }
        let headers = splitTableCells(lines[start])
        guard headers.count >= 2, isDelimiterLine(lines[start + 1], expectedCount: headers.count) else {
            return nil
        }

        var rows: [[String]] = []
        var renderedLines: [String] = [lines[start], lines[start + 1]]
        var index = start + 2
        let headerUsesLeadingPipe = lines[start]
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .hasPrefix("|")
        while index < lines.count {
            let line = lines[index]
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            let isTrailingPartialLine = !includeTrailingPartialTableRow &&
                !sourceEndsWithNewline &&
                index == lines.count - 1
            let canBeNoLeadingPipePartialRow = isTrailingPartialLine && !headerUsesLeadingPipe
            guard !trimmed.isEmpty,
                  line.contains("|") || canBeNoLeadingPipePartialRow,
                  !isDelimiterLine(line, expectedCount: headers.count) else {
                break
            }
            if isTrailingPartialLine {
                if line.contains("|") {
                    if includeParsedTableCells {
                        let cells = ChatStreamingMarkdownTableRowCache.shared.cells(
                            for: line,
                            expectedCount: headers.count
                        ) {
                            normalizedRow(splitTableCells(line), count: headers.count)
                        }
                        rows.append(cells)
                    }
                    renderedLines.append(
                        renderedRowLine(line, columnCount: headers.count, leadingPipe: headerUsesLeadingPipe)
                    )
                }
                index += 1
                break
            }
            if includeParsedTableCells {
                let cells = ChatStreamingMarkdownTableRowCache.shared.cells(
                    for: line,
                    expectedCount: headers.count
                ) {
                    normalizedRow(splitTableCells(line), count: headers.count)
                }
                rows.append(cells)
            }
            renderedLines.append(
                renderedRowLine(line, columnCount: headers.count, leadingPipe: headerUsesLeadingPipe)
            )
            index += 1
        }
        let consumedLineCount = index - start

        return ChatStreamingMarkdownParsedTable(
            table: ChatStreamingMarkdownTable(
                id: "table-\(start)",
                markdown: renderedLines.joined(separator: "\n"),
                headers: includeParsedTableCells ? normalizedRow(headers, count: headers.count) : [],
                rows: rows
            ),
            consumedLineCount: consumedLineCount
        )
    }

    private static func renderedRowLine(
        _ line: String,
        columnCount: Int,
        leadingPipe: Bool
    ) -> String {
        if let plainCount = fastPlainPipeCellCount(in: line), plainCount == columnCount {
            return line
        }
        let cells = splitTableCells(line, preservingPipeEscapes: true)
        guard cells.count != columnCount else { return line }
        let padded = normalizedRow(cells, count: columnCount)
        let body = padded.joined(separator: " | ")
        return leadingPipe ? "| \(body) |" : body
    }

    private static func fastPlainPipeCellCount(in line: String) -> Int? {
        return line.utf8.withContiguousStorageIfAvailable { buffer -> Int? in
            var start = 0
            var end = buffer.count
            while start < end {
                let b = buffer[start]
                if b == 0x20 || b == 0x09 || b == 0x0D || b == 0x0A {
                    start += 1
                } else {
                    break
                }
            }
            while end > start {
                let b = buffer[end - 1]
                if b == 0x20 || b == 0x09 || b == 0x0D || b == 0x0A {
                    end -= 1
                } else {
                    break
                }
            }
            guard start < end, buffer[start] < 0x80, buffer[end - 1] < 0x80 else { return nil }
            if buffer[start] == 0x7C { start += 1 }
            if end > start, buffer[end - 1] == 0x7C { end -= 1 }
            var pipes = 0
            var idx = start
            while idx < end {
                let b = buffer[idx]
                if b == 0x5C || b == 0x60 { return nil }
                if b == 0x7C { pipes += 1 }
                idx += 1
            }
            return pipes + 1
        } ?? nil
    }

    private static func splitTableCells(_ line: String, preservingPipeEscapes: Bool = false) -> [String] {
        let characters = Array(line.trimmingCharacters(in: .whitespacesAndNewlines))
        var cells: [String] = []
        var current = ""
        var index = 0
        while index < characters.count {
            let character = characters[index]
            if character == "\\",
               index + 1 < characters.count,
               characters[index + 1] == "|" {
                if preservingPipeEscapes { current.append("\\") }
                current.append("|")
                index += 2
                continue
            }
            if character == "|" {
                cells.append(current.trimmingCharacters(in: .whitespacesAndNewlines))
                current = ""
            } else {
                current.append(character)
            }
            index += 1
        }
        cells.append(current.trimmingCharacters(in: .whitespacesAndNewlines))
        if cells.first?.isEmpty == true {
            cells.removeFirst()
        }
        if cells.last?.isEmpty == true {
            cells.removeLast()
        }
        return cells
    }

    private static func normalizedRow(_ cells: [String], count: Int) -> [String] {
        if cells.count == count {
            return cells
        }
        if cells.count > count {
            return Array(cells.prefix(count))
        }
        return cells + Array(repeating: "", count: count - cells.count)
    }

    private static func isDelimiterLine(_ line: String, expectedCount: Int) -> Bool {
        // Fast-reject non-delimiter rows on the very first non-delimiter byte:
        // a valid GFM delimiter row can only contain '|', '-', ':', ' ', '\t', '\r', '\n'.
        let mayBeDelimiter = line.utf8.withContiguousStorageIfAvailable { buffer -> Bool in
            var hasDash = false
            for idx in 0..<buffer.count {
                let b = buffer[idx]
                switch b {
                case 0x2D: // '-'
                    hasDash = true
                case 0x7C, 0x3A, 0x20, 0x09, 0x0D, 0x0A: // '|', ':', ' ', '\t', '\r', '\n'
                    continue
                default:
                    return false
                }
            }
            return hasDash
        } ?? true
        guard mayBeDelimiter else { return false }

        let cells = splitTableCells(line)
        guard cells.count == expectedCount else { return false }
        return cells.allSatisfy { cell in
            let normalized = cell.replacingOccurrences(of: ":", with: "")
            return normalized.count >= 3 && normalized.allSatisfy { $0 == "-" }
        }
    }

    static func tableHeaderColumnCountForDetection(in line: String) -> Int? {
        let count = splitTableCells(line).count
        return count >= 2 ? count : nil
    }

    static func isDelimiterLineForDetection(_ line: String, expectedCount: Int) -> Bool {
        isDelimiterLine(line, expectedCount: expectedCount)
    }
}

private final class ChatStreamingMarkdownTableRowCache: @unchecked Sendable {
    static let shared = ChatStreamingMarkdownTableRowCache()

    private final class Box {
        let cells: [String]

        init(_ cells: [String]) {
            self.cells = cells
        }
    }

    private let cache = NSCache<NSString, Box>()
#if DEBUG
    private let metricsLock = NSLock()
    private var hitCount = 0
    private var missCount = 0
#endif

    private init() {
        cache.countLimit = 512
    }

    func cells(for line: String, expectedCount: Int, build: () -> [String]) -> [String] {
        let key = "\(expectedCount):\(line)" as NSString
        if let cached = cache.object(forKey: key) {
#if DEBUG
            recordHit()
#endif
            return cached.cells
        }
        let cells = build()
        cache.setObject(Box(cells), forKey: key)
#if DEBUG
        recordMiss()
#endif
        return cells
    }

#if DEBUG
    private func recordHit() {
        metricsLock.lock()
        hitCount += 1
        metricsLock.unlock()
    }

    private func recordMiss() {
        metricsLock.lock()
        missCount += 1
        metricsLock.unlock()
    }

    func resetForTesting() {
        cache.removeAllObjects()
        metricsLock.lock()
        hitCount = 0
        missCount = 0
        metricsLock.unlock()
    }

    var metricsForTesting: (hits: Int, misses: Int) {
        metricsLock.lock()
        defer { metricsLock.unlock() }
        return (hitCount, missCount)
    }
#endif
}

#if DEBUG
struct ChatStreamingMarkdownBlockParserTestBlock: Equatable {
    let kind: String
    let text: String
    let markdown: String
    let headers: [String]
    let rows: [[String]]
}

enum ChatStreamingMarkdownBlockParserTestSupport {
    static func containsTable(in text: String) -> Bool {
        ChatStreamingMarkdownBlockParser.containsTable(in: text)
    }

    static func blocks(
        in text: String,
        includeTrailingPartialTableRow: Bool
    ) -> [ChatStreamingMarkdownBlockParserTestBlock] {
        ChatStreamingMarkdownBlockParser.blocks(
            in: text,
            includeTrailingPartialTableRow: includeTrailingPartialTableRow,
            includeParsedTableCells: true
        ).map { block in
            switch block.kind {
            case .text(let content):
                return ChatStreamingMarkdownBlockParserTestBlock(
                    kind: "text",
                    text: content,
                    markdown: content,
                    headers: [],
                    rows: []
                )
            case .table(let table):
                return ChatStreamingMarkdownBlockParserTestBlock(
                    kind: "table",
                    text: "",
                    markdown: table.markdown,
                    headers: table.headers,
                    rows: table.rows
                )
            }
        }
    }

    static func incrementalBlocksSequence(
        steps: [String],
        includeTrailingPartialTableRow: Bool
    ) -> [[ChatStreamingMarkdownBlock]] {
        var state = ChatStreamingMarkdownIncrementalParseState()
        var outputs: [[ChatStreamingMarkdownBlock]] = []
        outputs.reserveCapacity(steps.count)
        for step in steps {
            let output = ChatStreamingMarkdownBlockParser.parseIncremental(
                in: step,
                includeTrailingPartialTableRow: includeTrailingPartialTableRow,
                state: state
            )
            state = output.nextState
            outputs.append(output.blocks)
        }
        return outputs
    }

    static func productionTableCellCounts(in text: String) -> (headers: Int, rows: Int)? {
        for block in ChatStreamingMarkdownBlockParser.blocks(in: text) {
            if case .table(let table) = block.kind {
                return (table.headers.count, table.rows.count)
            }
        }
        return nil
    }

    static func resetRowCache() {
        ChatStreamingMarkdownTableRowCache.shared.resetForTesting()
    }

    static var rowCacheMetrics: (hits: Int, misses: Int) {
        ChatStreamingMarkdownTableRowCache.shared.metricsForTesting
    }
}

#endif
