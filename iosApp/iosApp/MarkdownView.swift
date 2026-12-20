import SwiftUI
import SwiftStreamingMarkdown
import UIKit
import Shared

/// Visual treatment for rendered Markdown.
/// - `.standard`: chat-grade defaults (system font, tight spacing).
/// - `.magazine`: deep-read reader — serif body, generous line/paragraph
///   rhythm, larger serif headings, accented pull-quotes.
enum MarkdownStyle {
    case standard
    case magazine
    case compact
}

struct AmberMarkdownParseResult: @unchecked Sendable {
    let source: String
    let children: [PackedAstNode]
    let failed: Bool
}

private final class AmberMarkdownParseResultBox {
    let value: AmberMarkdownParseResult

    init(_ value: AmberMarkdownParseResult) {
        self.value = value
    }
}

private final class AmberMarkdownInlineCacheKey: NSObject {
    let source: String
    let startOffset: Int
    let endOffset: Int
    let bodyFontSizeTenth: Int
    let flattenedParagraphs: Bool

    init(source: String, startOffset: Int, endOffset: Int, bodyFontSizeTenth: Int, flattenedParagraphs: Bool) {
        self.source = source
        self.startOffset = startOffset
        self.endOffset = endOffset
        self.bodyFontSizeTenth = bodyFontSizeTenth
        self.flattenedParagraphs = flattenedParagraphs
    }

    override var hash: Int {
        var hasher = Hasher()
        hasher.combine(startOffset)
        hasher.combine(endOffset)
        hasher.combine(bodyFontSizeTenth)
        hasher.combine(flattenedParagraphs)
        hasher.combine(source)
        return hasher.finalize()
    }

    override func isEqual(_ object: Any?) -> Bool {
        guard let other = object as? AmberMarkdownInlineCacheKey else { return false }
        return startOffset == other.startOffset
            && endOffset == other.endOffset
            && bodyFontSizeTenth == other.bodyFontSizeTenth
            && flattenedParagraphs == other.flattenedParagraphs
            && source == other.source
    }
}

private final class AmberMarkdownAttributedBox {
    let value: AttributedString
    init(_ value: AttributedString) { self.value = value }
}

final class AmberMarkdownAstCache: @unchecked Sendable {
    static let shared = AmberMarkdownAstCache()

    private let cache = NSCache<NSString, AmberMarkdownParseResultBox>()
    private let inlineCache = NSCache<AmberMarkdownInlineCacheKey, AmberMarkdownAttributedBox>()
    #if DEBUG
    private let metricsLock = NSLock()
    private var ffiParseCount = 0
    #endif

    private init() {
        cache.countLimit = 200
        inlineCache.countLimit = 512
    }

    func clearMemoryCache() {
        cache.removeAllObjects()
        inlineCache.removeAllObjects()
    }

    fileprivate func cachedInlineAttributedString(
        source: String,
        startOffset: Int,
        endOffset: Int,
        bodyFontSize: CGFloat,
        flattenedParagraphs: Bool = false,
        build: () -> AttributedString
    ) -> AttributedString {
        let key = AmberMarkdownInlineCacheKey(
            source: source,
            startOffset: startOffset,
            endOffset: endOffset,
            bodyFontSizeTenth: Int((bodyFontSize * 10).rounded()),
            flattenedParagraphs: flattenedParagraphs
        )
        if let cached = inlineCache.object(forKey: key) {
            return cached.value
        }
        let built = build()
        inlineCache.setObject(AmberMarkdownAttributedBox(built), forKey: key)
        return built
    }

    func cachedResult(for markdown: String) -> AmberMarkdownParseResult? {
        cache.object(forKey: markdown as NSString)?.value
    }

    func result(for markdown: String) -> AmberMarkdownParseResult {
        let key = markdown as NSString
        if let cached = cache.object(forKey: key) {
            return cached.value
        }

        var source = markdown
        source.makeContiguousUTF8()
        #if DEBUG
        metricsLock.lock()
        ffiParseCount += 1
        metricsLock.unlock()
        #endif
        let result: AmberMarkdownParseResult
        if let data = MarkdownBridge.parse(source),
           let reader = PackedAstReader(data: data),
           let root = reader.root() {
            result = AmberMarkdownParseResult(source: source, children: root.children, failed: false)
        } else {
            result = AmberMarkdownParseResult(source: source, children: [], failed: true)
        }
        cache.setObject(AmberMarkdownParseResultBox(result), forKey: key)
        return result
    }

    @discardableResult
    func prewarm(_ markdowns: [String]) -> Task<Void, Never> {
        let uncached = markdowns.filter { !$0.isEmpty && cachedResult(for: $0) == nil }
        guard !uncached.isEmpty else {
            return Task {}
        }
        return Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            for markdown in uncached {
                if Task.isCancelled { return }
                _ = self.result(for: markdown)
            }
        }
    }

    @discardableResult
    func prewarm(_ markdown: String) -> Task<Void, Never> {
        prewarm([markdown])
    }

    #if DEBUG
    var ffiParseCountForTesting: Int {
        metricsLock.lock()
        defer { metricsLock.unlock() }
        return ffiParseCount
    }

    func resetForTesting() {
        clearMemoryCache()
        metricsLock.lock()
        ffiParseCount = 0
        metricsLock.unlock()
    }
    #endif
}

enum AmberMarkdownMath {
    static func blockLatex(from node: PackedAstNode, source: String) -> String {
        let raw = sliceSource(source, start: node.startOffset, end: node.endOffset)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let unwrapped: String

        if raw.hasPrefix("$$"), raw.hasSuffix("$$"), raw.count >= 4 {
            unwrapped = String(raw.dropFirst(2).dropLast(2))
        } else if raw.hasPrefix("\\["), raw.hasSuffix("\\]"), raw.count >= 4 {
            unwrapped = String(raw.dropFirst(2).dropLast(2))
        } else {
            unwrapped = raw
        }

        return unwrapped.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func sliceSource(_ source: String, start: Int, end: Int) -> String {
        guard start < end else { return "" }
        // Cached render sources are already native UTF-8; standalone math callers
        // may still provide an NSString-backed value. Conversion is a no-op once native.
        var source = source
        source.makeContiguousUTF8()
        guard let startIndex = source.utf8.index(
            source.utf8.startIndex,
            offsetBy: start,
            limitedBy: source.utf8.endIndex
        ), let endIndex = source.utf8.index(
            source.utf8.startIndex,
            offsetBy: end,
            limitedBy: source.utf8.endIndex
        ) else {
            return ""
        }
        return String(source[startIndex..<endIndex])
    }
}

private extension NodeType {
    /// Block-level nodes get their own layout; everything else is inline content that
    /// must be coalesced into a flowing Text (see `renderListItemContent`).
    var isBlockLevel: Bool {
        switch self {
        case .paragraph, .heading, .blockquote, .codeBlock,
             .listOrdered, .listUnordered, .listItem,
             .table, .tableHead, .tableRow, .tableCell,
             .horizontalRule, .htmlBlock, .mathBlock:
            return true
        default:
            return false
        }
    }
}

/// Two-pass table layout (same algorithm as the vendored SwiftStreamingMarkdown
/// `TableLayout`): pass 1 resolves each column width from the cells' unconstrained
/// ideal widths (capped at `maxColumnWidth`); pass 2 resolves each row height by
/// re-measuring every cell at its final column width, so wrapped multi-line cells
/// report their true height and rows never overlap.
///
/// Subviews must be supplied in row-major order with exactly
/// `columnCount` cells per row (header row first).
private struct AmberTableLayout: Layout {
    struct CacheData {
        let columnWidths: [CGFloat]
        let rowHeights: [CGFloat]
        let fingerprint: Int
        let subviewCount: Int
    }

    let columnCount: Int
    /// Cheap content signature built from each cell's markdown source offsets
    /// (not its measured size) — see `updateCache` for why this exists.
    let contentFingerprint: Int

    private let maxColumnWidth: CGFloat = 300
    private let defaultRowHeight: CGFloat = 44

    func makeCache(subviews: Subviews) -> CacheData {
        guard columnCount > 0, !subviews.isEmpty else {
            return CacheData(columnWidths: [], rowHeights: [], fingerprint: contentFingerprint, subviewCount: subviews.count)
        }
        let rowCount = (subviews.count + columnCount - 1) / columnCount

        // Pass 1: column widths from unconstrained ideal sizes, capped.
        var columnWidths = Array(repeating: CGFloat(0), count: columnCount)
        for row in 0..<rowCount {
            for col in 0..<columnCount {
                let index = row * columnCount + col
                guard index < subviews.count else { break }
                let size = subviews[index].sizeThatFits(.unspecified)
                columnWidths[col] = min(max(columnWidths[col], size.width), maxColumnWidth)
            }
        }

        // Pass 2: row heights re-measured at the resolved column widths.
        var rowHeights = Array(repeating: CGFloat(0), count: rowCount)
        for row in 0..<rowCount {
            var rowHeight: CGFloat = 0
            for col in 0..<columnCount {
                let index = row * columnCount + col
                guard index < subviews.count else { break }
                let height = subviews[index]
                    .sizeThatFits(ProposedViewSize(width: columnWidths[col], height: nil))
                    .height
                rowHeight = max(rowHeight, height.isFinite ? height : defaultRowHeight)
            }
            rowHeights[row] = rowHeight
        }

        return CacheData(columnWidths: columnWidths, rowHeights: rowHeights, fingerprint: contentFingerprint, subviewCount: subviews.count)
    }

    /// SwiftUI's default `updateCache` just calls `makeCache` again on *every*
    /// layout pass that touches this container. Inside the eager (non-lazy)
    /// `VStack` that hosts the whole loaded message history
    /// (`NativeChatTimelineView.body`, ChatCollectionMessageList.swift), a single
    /// unrelated row animating in (e.g. a new message bubble's entrance) forces the
    /// `VStack` to re-propose sizes to *every* child — including this table in a
    /// long-settled, unrelated older message — on every animation frame, even
    /// though nothing about this table changed.
    ///
    /// `makeCache` only ever reads subview content, never `proposal`, so it's safe
    /// to reuse the cache whenever both the content fingerprint and the subview
    /// count (columns × rows, including padded ragged-row cells) are unchanged.
    /// A streaming table growing by a row changes `subviewCount`; a cell's text
    /// changing while counts stay the same (e.g. a padded, still-empty cell in a
    /// partially-streamed row gaining text) changes `contentFingerprint` — either
    /// forces a real remeasure, so growing/streaming tables stay correct.
    func updateCache(_ cache: inout CacheData, subviews: Subviews) {
        if cache.fingerprint == contentFingerprint, cache.subviewCount == subviews.count {
            return
        }
        cache = makeCache(subviews: subviews)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout CacheData) -> CGSize {
        CGSize(
            width: cache.columnWidths.reduce(0, +),
            height: cache.rowHeights.reduce(0, +)
        )
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout CacheData) {
        guard columnCount > 0, bounds.origin.y.isFinite else { return }
        var y = bounds.minY
        for row in 0..<cache.rowHeights.count {
            var x = bounds.minX.isNaN ? 0 : bounds.minX
            let rowHeight = cache.rowHeights[row]
            for col in 0..<columnCount {
                let index = row * columnCount + col
                guard index < subviews.count else { break }
                subviews[index].place(
                    at: CGPoint(x: x, y: y),
                    anchor: .topLeading,
                    proposal: ProposedViewSize(width: cache.columnWidths[col], height: rowHeight)
                )
                x += cache.columnWidths[col]
            }
            y += rowHeight
        }
    }
}

struct AmberMarkdownView: View {
    let markdown: String
    var displaySetting: DisplaySetting? = nil
    var style: MarkdownStyle = .standard
    @Environment(\.chatArtifactPinAction) private var artifactPinAction
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.legibilityWeight) private var legibilityWeight
    private var fontScale: Double { IOSChatRenderPreferences.shared.fontScale }
    private var chatFont: String { IOSChatRenderPreferences.shared.chatFont }
    @ScaledMetric(relativeTo: .body) private var scaledBodyPointSize: CGFloat = IOSChatFont.defaultBodyPointSize

    private var boundedScale: Double {
        IOSChatFont.clampedScale(fontScale)
    }

    private var selectedFont: IOSChatFont {
        IOSChatFont(rawValue: chatFont) ?? .default
    }

    private var bodyFontSize: CGFloat {
        scaledBodyPointSize * boundedScale
    }

    var body: some View {
        let resolved = AmberMarkdownAstCache.shared.result(for: markdown)
        Group {
            if resolved.failed || resolved.children.isEmpty {
                Text(markdown)
            } else {
                blockStack(resolved.children, source: resolved.source)
            }
        }
        .font(selectedFont.font(size: bodyFontSize))
        .lineSpacing(3.2 * boundedScale)
        // UIHostingConfiguration cell self-sizing 会以无约束提案询问理想尺寸,
        // 裸 Text 按"理想单行宽度"报高 → 多行段落被按一行计高,历史行高度系统性
        // 低估、内容被裁(与 ChatMessageListSupport.swift:90-94 修过的 user 气泡
        // 单行化是同一个坑)。fixedSize(h:false,v:true) 让文本在提案宽度内折行、
        // 垂直按完整理想高度参与测量。
        .frame(maxWidth: .infinity, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
    }

    // MARK: - Block Rendering (Concrete Recursive Views — zero AnyView per block)

    private struct BlockNodeView: View {
        let parent: AmberMarkdownView
        let node: PackedAstNode
        let source: String

        var body: some View {
            parent.renderBlockBody(node, source: source)
        }
    }

    private struct ListItemNodeView: View {
        let parent: AmberMarkdownView
        let node: PackedAstNode
        let source: String

        var body: some View {
            parent.renderListItemContentBody(node, source: source)
        }
    }

    private func blockStack(_ nodes: [PackedAstNode], source: String) -> some View {
        VStack(alignment: .leading, spacing: style == .magazine ? 16 : 8) {
            ForEach(nodes) { node in
                renderBlock(node, source: source)
            }
        }
    }

    private func renderBlock(_ node: PackedAstNode, source: String) -> BlockNodeView {
        BlockNodeView(parent: self, node: node, source: source)
    }

    private func renderListItemContent(_ node: PackedAstNode, source: String) -> ListItemNodeView {
        ListItemNodeView(parent: self, node: node, source: source)
    }

    @ViewBuilder
    private func renderBlockBody(_ node: PackedAstNode, source: String) -> some View {
        switch node.type {
        case .paragraph:
            let t = buildInlineText(for: node, source: source)
            if style == .magazine {
                t.font(.system(size: 17 * boundedScale, design: .serif))
                    .lineSpacing(7 * boundedScale)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                t
            }

        case .heading:
            let t = renderHeading(node, source: source)
            if style == .magazine {
                // Extra air above headings establishes the magazine section rhythm.
                t.padding(.top, 10).frame(maxWidth: .infinity, alignment: .leading)
            } else {
                t
            }

        case .codeBlock:
            renderCodeBlock(node, source: source)

        case .blockquote:
            renderBlockquote(node, source: source)

        case .listUnordered:
            renderUnorderedList(node, source: source)

        case .listOrdered:
            renderOrderedList(node, source: source)

        case .horizontalRule:
            Divider()

        case .table:
            renderTable(node, source: source)

        case .listItem:
            renderListItemContent(node, source: source)

        case .mathBlock:
            let latex = AmberMarkdownMath.blockLatex(from: node, source: source)
            if latex.isEmpty {
                renderDefaultBlock(node, source: source)
            } else {
                BlockMathView(
                    latex: latex,
                    color: .primary,
                    pointSize: bodyFontSize
                )
                .frame(maxWidth: .infinity, alignment: .leading)
            }

        default:
            renderDefaultBlock(node, source: source)
        }
    }

    @ViewBuilder
    private func renderDefaultBlock(_ node: PackedAstNode, source: String) -> some View {
        if node.children.isEmpty {
            let raw = sliceSource(source, start: node.startOffset, end: node.endOffset)
            if !raw.isEmpty {
                Text(raw).font(selectedFont.font(size: bodyFontSize))
            }
        } else {
            buildInlineText(for: node, source: source)
        }
    }

    // MARK: - Heading

    private func renderHeading(_ node: PackedAstNode, source: String) -> Text {
        let level = node.headingLevel() ?? 1
        let baseSizes: [CGFloat] = style == .compact
            ? [19, 17.5, 16, 15, 14, 13.5]
            : (style == .magazine ? [26, 21, 18.5, 17, 16, 15] : ChatStreamingMarkdownTypography.baseHeadingSizes)
        let ratio = max(0.75, bodyFontSize / IOSChatFont.defaultBodyPointSize)
        let size = baseSizes[max(0, min(5, level - 1))] * ratio
        let inlineText = buildInlineText(for: node, source: source)
        if style == .magazine {
            return inlineText.font(.system(size: size, weight: .bold, design: .serif))
        }
        return inlineText.font(selectedFont.font(size: size).weight(.bold))
    }

    // MARK: - Code Block

    func codeBlockText(from node: PackedAstNode, source: String) -> String {
        // The block span includes its fence and language; text children contain only code.
        node.children.map { child in
            sliceSource(source, start: child.startOffset, end: child.endOffset)
        }.joined()
    }

    func inlineCodeText(from node: PackedAstNode, source: String) -> String {
        let raw = sliceSource(source, start: node.startOffset, end: node.endOffset)
        let fenceLength = raw.prefix { $0 == "`" }.count
        let code = String(raw.dropFirst(fenceLength).dropLast(fenceLength))
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
        if code.hasPrefix(" "), code.hasSuffix(" "), code.contains(where: { $0 != " " }) {
            return String(code.dropFirst().dropLast())
        }
        return code
    }

    private func renderCodeBlock(_ node: PackedAstNode, source: String) -> some View {
        let code = codeBlockText(from: node, source: source)
        let lang = node.codeLang()
        let showsWidgetPreview = lang.map { ["svg", "html"].contains($0.lowercased()) } == true
        return CodeBlockView(
            language: lang ?? "",
            code: code,
            autoWrap: displaySetting?.codeBlockAutoWrap ?? true,
            autoCollapse: displaySetting?.codeBlockAutoCollapse ?? false,
            headerAccessory: showsWidgetPreview || artifactPinAction != nil
                ? AnyView(ChatCodeBlockHeaderAccessory(code: code, language: lang, showsWidgetPreview: showsWidgetPreview))
                : nil
        )
        .textSelection(.enabled)
    }

    // MARK: - Table

    /// GFM table AST shape (mirrors pulldown-cmark's event stream, see
    /// native/markdown-parser/src/tree_builder.rs): `.table` has one `.tableHead`
    /// child (whose children are `.tableCell` directly) followed by zero or more
    /// `.tableRow` children (whose children are also `.tableCell` directly —
    /// cells are never wrapped in an extra row node inside `.tableHead`).
    @ViewBuilder
    private func renderTable(_ node: PackedAstNode, source: String) -> some View {
        let tableParts: (header: [PackedAstNode], body: [[PackedAstNode]]) = {
            var headerCells: [PackedAstNode] = []
            var bodyRows: [[PackedAstNode]] = []
            for child in node.children {
                switch child.type {
                case .tableHead:
                    headerCells = child.children.filter { $0.type == .tableCell }
                case .tableRow:
                    bodyRows.append(child.children.filter { $0.type == .tableCell })
                default:
                    break
                }
            }
            return (headerCells, bodyRows)
        }()
        let headerCells = tableParts.header
        let bodyRows = tableParts.body

        // Malformed/empty table: fall back to the default inline-text flattening
        // rather than rendering an empty box.
        if headerCells.isEmpty {
            buildInlineText(for: node, source: source)
        } else {
            let columnCount = headerCells.count
            let contentFingerprint = tableContentFingerprint(node, source: source, columnCount: columnCount)

            ScrollView(.horizontal, showsIndicators: false) {
                // Subviews are emitted in row-major order (header row first); the
                // layout maps index i to (row: i / columnCount, col: i % columnCount).
                AmberTableLayout(columnCount: columnCount, contentFingerprint: contentFingerprint) {
                    ForEach(Array(headerCells.enumerated()), id: \.offset) { _, cell in
                        renderTableCell(
                            cell, source: source,
                            isHeader: true, isLastRow: bodyRows.isEmpty
                        )
                    }
                    ForEach(Array(bodyRows.enumerated()), id: \.offset) { rowIndex, row in
                        // Pad/trim ragged rows so every layout row contributes exactly
                        // `columnCount` subviews and the index arithmetic stays valid.
                        ForEach(0..<columnCount, id: \.self) { colIndex in
                            renderTableCell(
                                colIndex < row.count ? row[colIndex] : nil, source: source,
                                isHeader: false, isLastRow: rowIndex == bodyRows.count - 1
                            )
                        }
                    }
                }
                .background(Color(.systemGray6).opacity(0.4))
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color(.separator), lineWidth: 0.5))
            }
            // 限制在列宽内横滑；否则宽表 ideal width 会撑破外层聊天 ScrollView。
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// 单元格测量只取决于：表格源文本（含每格内容与行内格式、行列数）、样式、
    /// 动态字号与粗体文本设置。指纹覆盖全部这些输入，任一变化都会重新测量；不变时
    /// `AmberTableLayout.updateCache` 跳过测量（历史区是非懒加载 VStack，兄弟行
    /// 做动画时这张表也会被要求重新布局）。
    private func tableContentFingerprint(_ node: PackedAstNode, source: String, columnCount: Int) -> Int {
        var hasher = Hasher()
        hasher.combine(columnCount)
        hasher.combine(style)
        hasher.combine(dynamicTypeSize)
        hasher.combine(legibilityWeight)
        hasher.combine(boundedScale)
        hasher.combine(chatFont)
        var source = source
        source.makeContiguousUTF8()
        let utf8 = source.utf8
        if let lower = utf8.index(utf8.startIndex, offsetBy: node.startOffset, limitedBy: utf8.endIndex),
           let upper = utf8.index(utf8.startIndex, offsetBy: node.endOffset, limitedBy: utf8.endIndex),
           lower <= upper {
            hasher.combine(String(decoding: utf8[lower..<upper], as: UTF8.self))
        } else {
            hasher.combine(source)
        }
        return hasher.finalize()
    }

    private func renderTableCell(
        _ cell: PackedAstNode?, source: String, isHeader: Bool, isLastRow: Bool
    ) -> some View {
        // No fixedSize / maxWidth here: AmberTableLayout measures each cell at the
        // resolved column width and proposes (columnWidth, rowHeight), so the Text
        // wraps naturally and never gets truncated or overlapped.
        let cellPointSize = style == .compact ? bodyFontSize * 0.92 : bodyFontSize
        let cellFont = isHeader
            ? selectedFont.font(size: cellPointSize).weight(.semibold)
            : selectedFont.font(size: cellPointSize)
        return (cell.map { buildInlineText(for: $0, source: source) } ?? Text(""))
            .font(cellFont)
            .multilineTextAlignment(.leading)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(isHeader ? Color(.systemGray6) : Color.clear)
            .overlay(alignment: .bottom) {
                if !isLastRow {
                    // Per-cell bottom hairline; adjacent cells join into a full row rule.
                    Rectangle()
                        .fill(Color(.separator))
                        .frame(height: 0.5)
                }
            }
    }

    // MARK: - Blockquote

    private func renderBlockquote(_ node: PackedAstNode, source: String) -> some View {
        let isMagazine = style == .magazine
        return HStack(spacing: 0) {
            RoundedRectangle(cornerRadius: 2)
                .fill(isMagazine ? AmberTheme.accent.opacity(0.55) : Color.secondary.opacity(0.4))
                .frame(width: isMagazine ? 3 : 4)
            VStack(alignment: .leading, spacing: 4) {
                ForEach(node.children) { child in
                    renderBlock(child, source: source)
                }
            }
            .padding(.leading, isMagazine ? 16 : 12)
            .padding(.vertical, isMagazine ? 6 : 0)
            .foregroundStyle(.secondary)
        }
        .padding(.vertical, isMagazine ? 4 : 0)
        .background {
            if isMagazine {
                RoundedRectangle(cornerRadius: 8)
                    .fill(AmberTheme.accent.opacity(0.05))
            }
        }
    }

    // MARK: - Lists

    private func renderUnorderedList(_ node: PackedAstNode, source: String) -> some View {
        let bulletDiameter = max(4.5, round(bodyFontSize * 0.30 * 2) / 2)
        let bulletTopPadding = max(5.5, round(bodyFontSize * 0.44 * 2) / 2)
        return VStack(alignment: .leading, spacing: 5.5) {
            ForEach(Array(node.children.enumerated()), id: \.offset) { _, child in
                HStack(alignment: .top, spacing: 8) {
                    Circle()
                        .fill(AmberTheme.accent)
                        .frame(width: bulletDiameter, height: bulletDiameter)
                        .padding(.top, bulletTopPadding)
                    renderListItemContent(child, source: source)
                        .font(selectedFont.font(size: bodyFontSize))
                        .foregroundStyle(AmberTheme.foreground)
                        .lineSpacing(3.2 * boundedScale)
                }
            }
        }
    }

    private func renderOrderedList(_ node: PackedAstNode, source: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(Array(node.children.enumerated()), id: \.offset) { index, child in
                HStack(alignment: .top, spacing: 8) {
                    Text("\(index + 1).")
                    renderListItemContent(child, source: source)
                }
            }
        }
    }

    @ViewBuilder
    private func renderListItemContentBody(_ node: PackedAstNode, source: String) -> some View {
        let children = node.children.filter { $0.type != .taskListMarker }
        // Loose item (all paragraphs) → flatten every paragraph's inline runs into one
        // flowing Text.
        if !children.isEmpty, children.allSatisfy({ $0.type == .paragraph }) {
            Text(AmberMarkdownAstCache.shared.cachedInlineAttributedString(
                source: source,
                startOffset: node.startOffset,
                endOffset: node.endOffset,
                bodyFontSize: bodyFontSize,
                flattenedParagraphs: true
            ) {
                buildInlineAttrString(children.flatMap(\.children), source: source)
            })
        } else {
            // Tight item: the parser puts inline content (text/strong/emphasis/link/breaks)
            // DIRECTLY under the listItem with no paragraph wrapper. Rendering each inline
            // node as its own block put every fragment — and each `[1]` / `**` token — on a
            // separate line. Coalesce consecutive inline nodes into ONE flowing Text; keep
            // genuine block children (nested lists, code) as their own blocks.
            let segments = listItemSegments(children)
            if segments.count == 1, case .inline(let nodes) = segments[0] {
                Text(AmberMarkdownAstCache.shared.cachedInlineAttributedString(
                    source: source,
                    startOffset: node.startOffset,
                    endOffset: node.endOffset,
                    bodyFontSize: bodyFontSize
                ) {
                    buildInlineAttrString(nodes, source: source)
                })
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(segments.enumerated()), id: \.offset) { _, segment in
                        switch segment {
                        case .inline(let nodes):
                            buildInlineText(nodes, source: source)
                        case .block(let blockNode):
                            renderBlock(blockNode, source: source)
                        }
                    }
                }
            }
        }
    }

    private enum ListItemSegment {
        case inline([PackedAstNode])
        case block(PackedAstNode)
    }

    /// Split list-item children into consecutive inline runs and block nodes, so a run
    /// of inline content renders as one flowing Text while genuine block children keep
    /// their own layout.
    private func listItemSegments(_ children: [PackedAstNode]) -> [ListItemSegment] {
        var segments: [ListItemSegment] = []
        var inlineRun: [PackedAstNode] = []
        func flushInline() {
            if !inlineRun.isEmpty {
                segments.append(.inline(inlineRun))
                inlineRun.removeAll()
            }
        }
        for child in children {
            if child.type.isBlockLevel {
                flushInline()
                segments.append(.block(child))
            } else {
                inlineRun.append(child)
            }
        }
        flushInline()
        return segments
    }

    // MARK: - Inline Text Concatenation

    /// Build a SwiftUI `Text` by constructing an AttributedString from inline children.
    /// Avoids the deprecated `Text + Text` operator (deprecated in iOS 26).
    private func buildInlineText(for node: PackedAstNode, source: String) -> Text {
        Text(AmberMarkdownAstCache.shared.cachedInlineAttributedString(
            source: source,
            startOffset: node.startOffset,
            endOffset: node.endOffset,
            bodyFontSize: bodyFontSize
        ) {
            buildInlineAttrString(node.children, source: source)
        })
    }

    private func buildInlineText(_ nodes: [PackedAstNode], source: String) -> Text {
        Text(buildInlineAttrString(nodes, source: source))
    }

    /// Concatenate adjacent `.text` siblings before rejected-strong repair.
    /// pulldown-cmark emits each leftover `*` as its own Text node, so a
    /// per-node regex never sees `**…**`.
    private func buildInlineAttrString(_ nodes: [PackedAstNode], source: String) -> AttributedString {
        var attrStr = AttributedString()
        var textRun: [String] = []
        func flushText() {
            guard !textRun.isEmpty else { return }
            attrStr.append(Self.repairRejectedStrong(inAdjacentTextFragments: textRun))
            textRun.removeAll(keepingCapacity: true)
        }
        for node in nodes {
            switch node.type {
            case .text:
                let raw = sliceSource(source, start: node.startOffset, end: node.endOffset)
                if !raw.isEmpty { textRun.append(raw) }
            case .softBreak:
                flushText()
                if let last = attrStr.characters.last, !last.isWhitespace, !isCJK(last) {
                    attrStr.append(AttributedString(" "))
                }
            case .hardBreak:
                flushText()
                attrStr.append(AttributedString("\n"))
            default:
                flushText()
                if let part = renderInlineAttr(node, source: source) {
                    attrStr.append(part)
                }
            }
        }
        flushText()
        return attrStr
    }

    /// Render a single inline node into an AttributedString fragment.
    private func renderInlineAttr(_ node: PackedAstNode, source: String) -> AttributedString? {
        switch node.type {
        case .text:
            let raw = sliceSource(source, start: node.startOffset, end: node.endOffset)
            guard !raw.isEmpty else { return nil }
            return Self.repairRejectedStrong(in: raw)

        case .softBreak, .hardBreak:
            // Handled with neighbour context in buildInlineAttrString's loop so a soft
            // break can collapse to a space (or nothing, between CJK) instead of a hard
            // newline. Returning nil here keeps the default branch from slicing the raw
            // "\n" back in.
            return nil

        case .emphasis:
            var result = buildInlineAttrString(node.children, source: source)
            // Use a presentation intent (not an absolute font) so italic composes with
            // the resolved base font — including the magazine serif and heading sizes.
            result.inlinePresentationIntent = .emphasized
            return result

        case .strong:
            var result = buildInlineAttrString(node.children, source: source)
            result.inlinePresentationIntent = .stronglyEmphasized
            return result

        case .strikethrough:
            var result = buildInlineAttrString(node.children, source: source)
            result.strikethroughStyle = .single
            return result

        case .inlineCode:
            let raw = inlineCodeText(from: node, source: source)
            guard !raw.isEmpty else { return nil }
            var result = AttributedString(raw)
            result.font = .system(size: max(12, round(bodyFontSize * 0.90 * 10) / 10), design: .monospaced)
            return result

        case .link:
            var result = buildInlineAttrString(node.children, source: source)
            result.foregroundColor = AmberTheme.accent
            result.underlineStyle = .single
            if let urlString = node.linkHref(), let url = safeMarkdownLinkURL(from: urlString) {
                result.link = url
            }
            return result

        case .image:
            let alt = sliceSource(source, start: node.startOffset, end: node.endOffset)
            return AttributedString("[\(alt)]")

        default:
            if !node.children.isEmpty {
                return buildInlineAttrString(node.children, source: source)
            }
            let raw = sliceSource(source, start: node.startOffset, end: node.endOffset)
            guard !raw.isEmpty else { return nil }
            return AttributedString(raw)
        }
    }

    private func safeMarkdownLinkURL(from raw: String) -> URL? {
        if let external = ChatMarkdownOpenURLPolicy.url(from: raw) {
            return external
        }
        return MemoryWikiLinkResolver.encodeRelativeHref(raw)
    }

    /// CommonMark flanking 规则会拒绝若干模型高频粗体形态（`**（重点）**`、
    /// CJK 紧邻的 `__…__`、`**“引号词”热潮**` 等）。pulldown-cmark 还会把
    /// 未配对的 `**` 拆成相邻的单个 `*` Text 节点，逐节点修看不到成对定界符。
    /// 完成态渲染先拼接相邻文本再修。已被正常解析的粗体不在 Text 节点里，
    /// 所以只作用于解析器拒绝的部分。与 vendor
    /// `RejectedEmphasisRepairRewriter` 同口径，两处正则必须同步。
    // Swift Regex 不支持 lookbehind：把「内容不得以空白收尾」折进捕获组
    // （内容末字符显式匹配为非空白、非定界符），与 vendor 侧保持同式。
    private static let rejectedStarStrong = try? Regex("\\*\\*(?!\\s)([^*]*?[^\\s*])\\*\\*")
    private static let rejectedUnderscoreStrong = try? Regex("__(?!\\s)([^_]*?[^\\s_])__")

    /// internal 供定点测试直驱；生产经相邻 Text 拼接后调用。
    static func repairRejectedStrong(inAdjacentTextFragments fragments: [String]) -> AttributedString {
        repairRejectedStrong(in: fragments.joined())
    }

    static func repairRejectedStrong(in raw: String) -> AttributedString {
        // Fast UTF-8 byte gate: rejected strong markers require `**` (0x2A 0x2A)
        // or `__` (0x5F 0x5F). Skip both Swift Regex engines completely when absent.
        let (hasDoubleStar, hasDoubleUnderscore) = scanRejectedStrongTriggers(in: raw)
        guard hasDoubleStar || hasDoubleUnderscore else {
            return AttributedString(raw)
        }
        guard let star = rejectedStarStrong, let underscore = rejectedUnderscoreStrong else {
            return AttributedString(raw)
        }
        var ranges: [Range<String.Index>] = []
        if hasDoubleStar {
            ranges.append(contentsOf: raw.matches(of: star).map(\.range))
        }
        if hasDoubleUnderscore {
            ranges.append(contentsOf: raw.matches(of: underscore).map(\.range))
        }
        guard !ranges.isEmpty else { return AttributedString(raw) }
        ranges.sort { $0.lowerBound < $1.lowerBound }

        // 重叠区间取最早一个，不做意图猜测（与 vendor rewriter 一致）。
        var kept: [Range<String.Index>] = []
        for range in ranges {
            if let last = kept.last, range.lowerBound < last.upperBound { continue }
            kept.append(range)
        }

        var result = AttributedString()
        var cursor = raw.startIndex
        for range in kept {
            if cursor < range.lowerBound {
                result.append(AttributedString(String(raw[cursor..<range.lowerBound])))
            }
            var strong = AttributedString(String(raw[range].dropFirst(2).dropLast(2)))
            strong.inlinePresentationIntent = .stronglyEmphasized
            result.append(strong)
            cursor = range.upperBound
        }
        if cursor < raw.endIndex {
            result.append(AttributedString(String(raw[cursor...])))
        }
        return result
    }

    private static func scanRejectedStrongTriggers(in raw: String) -> (hasDoubleStar: Bool, hasDoubleUnderscore: Bool) {
        if let fast = raw.utf8.withContiguousStorageIfAvailable({ buffer -> (Bool, Bool) in
            let count = buffer.count
            guard count >= 5 else { return (false, false) }
            var starPairs = 0
            var underscorePairs = 0
            var prev: UInt8 = 0
            for i in 0..<count {
                let b = buffer[i]
                if b == 0x2A && prev == 0x2A {
                    starPairs += 1
                    prev = 0
                } else if b == 0x5F && prev == 0x5F {
                    underscorePairs += 1
                    prev = 0
                } else {
                    prev = b
                }
            }
            return (starPairs >= 2, underscorePairs >= 2)
        }) {
            return fast
        }
        var starPairs = 0
        var underscorePairs = 0
        var prev: UInt8 = 0
        for b in raw.utf8 {
            if b == 0x2A && prev == 0x2A {
                starPairs += 1
                prev = 0
            } else if b == 0x5F && prev == 0x5F {
                underscorePairs += 1
                prev = 0
            } else {
                prev = b
            }
        }
        return (starPairs >= 2, underscorePairs >= 2)
    }

    /// Whether a character belongs to a CJK script (or CJK/fullwidth punctuation), used
    /// to decide that a soft break between such characters needs no joining space.
    private func isCJK(_ c: Character) -> Bool {
        for scalar in c.unicodeScalars {
            switch scalar.value {
            case 0x3000...0x303F,   // CJK symbols & punctuation
                 0x3040...0x30FF,   // Hiragana + Katakana
                 0x3400...0x4DBF,   // CJK Unified Ideographs Ext A
                 0x4E00...0x9FFF,   // CJK Unified Ideographs
                 0xF900...0xFAFF,   // CJK Compatibility Ideographs
                 0xFF00...0xFFEF:   // Halfwidth & Fullwidth forms
                return true
            default:
                continue
            }
        }
        return false
    }

    // MARK: - Source Slicing

    /// Slice the source string using UTF-8 byte offsets from the AST.
    private func sliceSource(_ source: String, start: Int, end: Int) -> String {
        guard start < end else { return "" }
        // Cached render sources are already native UTF-8; standalone math callers
        // may still provide an NSString-backed value. Conversion is a no-op once native.
        var source = source
        source.makeContiguousUTF8()
        guard let startIdx = source.utf8.index(
            source.utf8.startIndex, offsetBy: start, limitedBy: source.utf8.endIndex
        ), let endIdx = source.utf8.index(
            source.utf8.startIndex, offsetBy: end, limitedBy: source.utf8.endIndex
        ) else {
            return ""
        }
        return String(source[startIdx..<endIdx])
    }
}
