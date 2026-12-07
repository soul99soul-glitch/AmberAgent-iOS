import SwiftUI
import Observation
import Shared
import SwiftStreamingMarkdown

extension EnvironmentValues {
    @Entry var chatBubbleOwnsInitialTextFade = false
    /// Stable key of the outer segmented assistant card when the card itself performs
    /// the unified initial entrance for its first committed block batch.
    @Entry var chatSegmentedCardEntranceKey: String? = nil
}

/// Tracks whether a segmented-delivery assistant message has finished parsing its
/// first non-empty `RenderableDocument` block. Until this flips to `true`, the
/// bubble container (`ChatAssistantStack` + `ChatAgentName()`) stays unpresented
/// at zero height and the single-line task activity row remains visible, so the
/// bubble container and first rendered block enter atomically on the exact same frame.
@MainActor
@Observable
final class ChatSegmentedBubbleReadiness {
    static let shared = ChatSegmentedBubbleReadiness()
    private(set) var readyMessageIDs: Set<String> = []
    private var activeSegmentedPacingOwners: [String: Set<ObjectIdentifier>] = [:]
    private var readyCardKeys: Set<String> = []
    @ObservationIgnored private var readyCardOrder: [String] = []
    #if DEBUG
    static var prewarmGateForTesting: (@Sendable () async -> Void)?
    #endif

    func isReady(messageID: String?) -> Bool {
        guard let messageID, !messageID.isEmpty else { return true }
        return readyMessageIDs.contains(messageID)
    }

    func markReady(messageID: String?) {
        guard let messageID, !messageID.isEmpty, !readyMessageIDs.contains(messageID) else { return }
        readyMessageIDs.insert(messageID)
    }

    func isSegmentedPacingActive(messageID: String?) -> Bool {
        guard let messageID, !messageID.isEmpty else { return false }
        return activeSegmentedPacingOwners[messageID] != nil
    }

    func setSegmentedPacingActive(_ active: Bool, messageID: String?, owner: ObjectIdentifier) {
        guard let messageID, !messageID.isEmpty else { return }
        var owners = activeSegmentedPacingOwners[messageID] ?? []
        if active {
            guard owners.insert(owner).inserted else { return }
        } else {
            guard owners.remove(owner) != nil else { return }
        }
        activeSegmentedPacingOwners[messageID] = owners.isEmpty ? nil : owners
    }

    func isCardReady(_ key: String) -> Bool {
        readyCardKeys.contains(key)
    }

    func markCardReady(_ key: String) {
        guard !readyCardKeys.contains(key) else { return }
        var next = readyCardKeys
        next.insert(key)
        readyCardOrder.append(key)
        if readyCardOrder.count > 512 {
            next.remove(readyCardOrder.removeFirst())
        }
        readyCardKeys = next
    }

    func reset(messageID: String?) {
        guard let messageID, !messageID.isEmpty else { return }
        readyMessageIDs.remove(messageID)
        activeSegmentedPacingOwners.removeValue(forKey: messageID)
    }

    func resetAllForTesting() {
        readyMessageIDs.removeAll()
        activeSegmentedPacingOwners.removeAll()
        readyCardKeys.removeAll()
        readyCardOrder.removeAll()
    }
}

struct ChatStableStreamingMarkdownView: View {
    @MainActor static func clearMemoryCache(preservingMessageIDs ids: Set<String>) {
        ChatStableStreamingMarkdownController.clearMemoryCache(preservingMessageIDs: ids)
    }

    @Environment(\.chatStreamingTailCoordinator) private var tailCoordinator
    @Environment(\.chatBubbleOwnsInitialTextFade) private var bubbleOwnsInitialTextFade
    @Environment(\.chatSegmentedCardEntranceKey) private var segmentedCardEntranceKey
    @Environment(\.markdownSegmentedBlockEntrance) private var segmentedBlockEntrance
    @Environment(\.markdownLayoutInvalidationID) private var layoutInvalidationID
    @Environment(\.chatStreamingGraphMessageID) private var streamingGraphMessageID
    let text: String
    let config: SwiftStreamingMarkdown.MarkdownRenderConfig
    var cacheIdentity: String? = nil
    var preservesRenderedTable = false
    @StateObject private var controller = ChatStableStreamingMarkdownController()

    private struct RenderedChunk: Identifiable {
        let id: String
        let renderable: SwiftStreamingMarkdown.RenderableDocument
        let isFrozen: Bool
    }

    var body: some View {
        let _ = ChatTimelineRowLayoutInvalidation.markRowDirty(layoutInvalidationID)
        let visualHash = ChatStableStreamingMarkdownController.cachedVisualConfigHash(for: config)
        let resolution = controller.resolution(
            for: text,
            config: config,
            visualConfigHash: visualHash,
            cacheIdentity: cacheIdentity,
            preservesRenderedTable: preservesRenderedTable
        )
        let segmentedEntranceNamespace = segmentedBlockEntrance
            ? (cacheIdentity ?? streamingGraphMessageID ?? layoutInvalidationID)
            : nil
        // A cached renderable can mount before its parse task registers the
        // initial batch. Give the outer card exclusive ownership until it is laid out.
        let animatesSegmentedBlocks = segmentedBlockEntrance
            && (segmentedCardEntranceKey.map { ChatSegmentedBubbleReadiness.shared.isCardReady($0) } ?? true)
        let frozenConfig = controller.frozenConfig(for: config, visualConfigHash: visualHash)
        let chunks = buildRenderedChunks(resolution: resolution)
        let tailAnimateInitialText = !resolution.suppressesInitialFade && (!bubbleOwnsInitialTextFade || preservesRenderedTable)

        // Unified `VStack { ForEach(chunks) }` keeps `chunk-0`'s SwiftUI structural
        // identity intact when it transitions from active tail to frozen prefix and
        // `chunk-1` opens below it, preventing unmount/re-fade flicker.
        VStack(alignment: .leading, spacing: config.blockSpacing) {
            ForEach(chunks) { chunk in
                let chunkNamespace = ChatStableStreamingMarkdownController.chunkNamespace(
                    base: segmentedEntranceNamespace,
                    chunkID: chunk.id
                )
                SwiftStreamingMarkdown.DocumentView(
                    renderableDocument: chunk.renderable,
                    config: chunk.isFrozen ? frozenConfig : config,
                    // Frozen prefix chunks are already visible; never re-fade them.
                    // Bubble and text enter together. Tail appends and tables keep their own animations.
                    animateInitialText: chunk.isFrozen ? false : tailAnimateInitialText,
                    usesLayerBackedTableAnimation: chunk.isFrozen ? false : config.shouldAnimateText,
                    usesTextKit1ForAttachmentFreeText: true
                )
                .environment(\.markdownSegmentedBlockEntrance, animatesSegmentedBlocks)
                .environment(\.markdownSegmentedBlockEntranceNamespace, chunkNamespace)
                .environment(\.markdownStreamingTailSink, (!chunk.isFrozen && tailCoordinator != nil) ? controller.tailSink : nil)
            }
        }
            .modifier(ChatStreamingRevealProgressModifier(progress: .init(
                hasPendingReveal: !controller.hasRendered(text))))
            .task(id: ChatStableStreamingMarkdownParseKey(
                text: text,
                animate: config.shouldAnimateText,
                configHash: visualHash,
                cacheIdentity: cacheIdentity,
                hasTailCoordinator: tailCoordinator != nil,
                segmentedEntranceNamespace: segmentedEntranceNamespace,
                segmentedCardEntranceKey: segmentedCardEntranceKey,
                preservesRenderedTable: preservesRenderedTable
            )) {
                controller.scheduleParse(
                    text: text,
                    config: config,
                    cacheIdentity: cacheIdentity,
                    tailCoordinator: tailCoordinator,
                    readinessMessageID: segmentedBlockEntrance ? (streamingGraphMessageID ?? layoutInvalidationID) : nil,
                    segmentedEntranceNamespace: segmentedEntranceNamespace,
                    segmentedCardEntranceKey: segmentedCardEntranceKey,
                    preservesRenderedTable: preservesRenderedTable
                )
            }
    }

    private func buildRenderedChunks(
        resolution: ChatStableStreamingMarkdownController.Resolution
    ) -> [RenderedChunk] {
        if resolution.frozenChunks.isEmpty {
            let holdsPlaceholderForMarkdownSyntax = resolution.tailRenderable == nil
                && bubbleOwnsInitialTextFade
                && !segmentedBlockEntrance
                && !preservesRenderedTable
                && !ChatStableStreamingMarkdownController.isPlainTextSafeForPlaceholder(text)
            // 占位按空行拆段：空行不再按整行文本高度渲染，段间距由 BlockView 的
            // blockSpacing 提供，使冷行首帧高度贴近异步解析后的真实高度，
            // 消除历史行首次实例化时"占位偏高→解析后整章收缩"的可见位移。
            // 实时新气泡首帧若含 Markdown 语法（**、##、列表等），则暂不落未格式化纯文本占位，
            // 避免外层淡入半途被解析结果替换造成二次闪跳。
            let renderable = resolution.tailRenderable
                ?? ((segmentedBlockEntrance || holdsPlaceholderForMarkdownSyntax || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    ? SwiftStreamingMarkdown.RenderableDocument.empty
                    : SwiftStreamingMarkdown.RenderableDocument(
                        plainText: text,
                        id: "0",
                        config: config,
                        splittingParagraphsOnBlankLines: true
                    ))
            return [RenderedChunk(id: resolution.tailChunkID, renderable: renderable, isFrozen: false)]
        }

        var result: [RenderedChunk] = []
        result.reserveCapacity(resolution.frozenChunks.count + 1)
        for frozen in resolution.frozenChunks {
            result.append(RenderedChunk(id: frozen.id, renderable: frozen.renderable, isFrozen: true))
        }
        if let tailRenderable = resolution.tailRenderable,
           tailRenderable != SwiftStreamingMarkdown.RenderableDocument.empty {
            result.append(RenderedChunk(id: resolution.tailChunkID, renderable: tailRenderable, isFrozen: false))
        }
        return result
    }
}

private struct ChatStableStreamingMarkdownParseKey: Equatable {
    let text: String
    let animate: Bool
    let configHash: Int
    let cacheIdentity: String?
    let hasTailCoordinator: Bool
    let segmentedEntranceNamespace: String?
    let segmentedCardEntranceKey: String?
    let preservesRenderedTable: Bool
}

/// Pure CommonMark-safe top-level boundary splitter used by `ChatStableStreamingMarkdownController`
/// to freeze completed prefix chunks so background parsing and main-thread `appendedTailRange`
/// stay O(active tail length) instead of O(full document length).
enum ChatStableStreamingMarkdownPrefixSplitter {
    struct SplitSlice: Equatable, Sendable {
        let startUTF8Offset: Int
        let endUTF8Offset: Int
        let nextStartUTF8Offset: Int
    }

    static let liveFreezeChunkBytes = 1_024
    static let segmentedFreezeChunkBytes = 512

    /// Finds CommonMark-safe top-level freeze boundaries starting at `tailStartUTF8Offset`.
    /// Never splits inside code fences, display math blocks, loose lists, indented continuations,
    /// or documents containing Markdown reference link definitions (`[id]: url`).
    /// Also enforces `endUTF8Offset >= minimumSplitEndUTF8Offset` so an already-rendered active
    /// chunk never shrinks or re-fades.
    static func nextFreezeSplits(
        in text: String,
        tailStartUTF8Offset: Int,
        minimumChunkBytes: Int,
        minimumSplitEndUTF8Offset: Int
    ) -> [SplitSlice] {
        guard minimumChunkBytes > 0 else { return [] }
        if let fast = text.utf8.withContiguousStorageIfAvailable({ buffer in
            computeSplits(
                in: buffer,
                tailStartUTF8Offset: tailStartUTF8Offset,
                minimumChunkBytes: minimumChunkBytes,
                minimumSplitEndUTF8Offset: minimumSplitEndUTF8Offset
            )
        }) {
            return fast
        }
        var copy = text
        copy.makeContiguousUTF8()
        return copy.utf8.withContiguousStorageIfAvailable { buffer in
            computeSplits(
                in: buffer,
                tailStartUTF8Offset: tailStartUTF8Offset,
                minimumChunkBytes: minimumChunkBytes,
                minimumSplitEndUTF8Offset: minimumSplitEndUTF8Offset
            )
        } ?? []
    }

    private static func computeSplits(
        in buffer: UnsafeBufferPointer<UInt8>,
        tailStartUTF8Offset: Int,
        minimumChunkBytes: Int,
        minimumSplitEndUTF8Offset: Int
    ) -> [SplitSlice] {
        let count = buffer.count
        guard tailStartUTF8Offset >= 0,
              count - tailStartUTF8Offset > minimumChunkBytes else {
            return []
        }
        // If the remaining text contains a reference link definition (`[label]: ...`),
        // keep it in a single parse so reference links resolve across blocks.
        if containsReferenceLinkDefinition(in: buffer, from: tailStartUTF8Offset) {
            return []
        }

        var splits: [SplitSlice] = []
        var fenceMarker: UInt8 = 0
        var fenceLen = 0
        var insideMath = false
        var inListBlock = false
        var currentChunkStart = tailStartUTF8Offset
        var lastNonBlankEnd = tailStartUTF8Offset
        var hasNonBlankInCurrentChunk = false
        var sawBlankSinceLastNonBlank = false

        var i = tailStartUTF8Offset
        while i < count {
            let lineStart = i
            while i < count && buffer[i] != 0x0A && buffer[i] != 0x0D {
                i += 1
            }
            let lineContentEnd = i
            let hasNewline = i < count
            if i < count {
                if buffer[i] == 0x0D && i + 1 < count && buffer[i + 1] == 0x0A {
                    i += 2
                } else {
                    i += 1
                }
            }

            // Compute leading spaces & trimmed bounds.
            var leadingSpaces = 0
            var hasLeadingTab = false
            var p = lineStart
            while p < lineContentEnd {
                let b = buffer[p]
                if b == 0x20 {
                    leadingSpaces += 1
                    p += 1
                } else if b == 0x09 {
                    hasLeadingTab = true
                    p += 1
                } else {
                    break
                }
            }
            var trimmedEnd = lineContentEnd
            while trimmedEnd > p && (buffer[trimmedEnd - 1] == 0x20 || buffer[trimmedEnd - 1] == 0x09) {
                trimmedEnd -= 1
            }
            let trimmedLen = trimmedEnd - p

            // 1. Inside code fence.
            if fenceMarker != 0 {
                if trimmedLen >= fenceLen {
                    var run = 0
                    while p + run < trimmedEnd && buffer[p + run] == fenceMarker {
                        run += 1
                    }
                    if run >= fenceLen && run == trimmedLen {
                        fenceMarker = 0
                        fenceLen = 0
                    }
                }
                sawBlankSinceLastNonBlank = false
                lastNonBlankEnd = lineContentEnd
                hasNonBlankInCurrentChunk = true
                continue
            }

            // 2. Inside display math block.
            if insideMath {
                if trimmedLen >= 2 && buffer[p] == 0x24 && buffer[p + 1] == 0x24 {
                    let isSingleLine = trimmedLen >= 4
                        && buffer[trimmedEnd - 2] == 0x24
                        && buffer[trimmedEnd - 1] == 0x24
                    if !isSingleLine {
                        insideMath = false
                    }
                }
                sawBlankSinceLastNonBlank = false
                lastNonBlankEnd = lineContentEnd
                hasNonBlankInCurrentChunk = true
                continue
            }

            // 3. Blank line outside fence/math.
            if trimmedLen == 0 {
                if hasNonBlankInCurrentChunk {
                    sawBlankSinceLastNonBlank = true
                }
                continue
            }

            // 4. Non-blank line outside fence/math.
            let isListItem = isListMarkerLine(in: buffer, start: p, end: trimmedEnd)
            let isIndented = hasLeadingTab || leadingSpaces >= 2

            if sawBlankSinceLastNonBlank {
                let safeToSplit = !isIndented
                    && !(inListBlock && isListItem)
                    && (lastNonBlankEnd - currentChunkStart) >= minimumChunkBytes
                    && lastNonBlankEnd >= minimumSplitEndUTF8Offset
                if safeToSplit {
                    splits.append(SplitSlice(
                        startUTF8Offset: currentChunkStart,
                        endUTF8Offset: lastNonBlankEnd,
                        nextStartUTF8Offset: lineStart
                    ))
                    currentChunkStart = lineStart
                    inListBlock = isListItem
                } else {
                    inListBlock = (inListBlock && (isListItem || isIndented)) || isListItem
                }
            } else if !hasNonBlankInCurrentChunk {
                inListBlock = isListItem
            } else if isListItem {
                inListBlock = true
            }

            // Check if this non-blank line opens a code fence or display math block.
            if trimmedLen >= 3 && (buffer[p] == 0x60 || buffer[p] == 0x7E) {
                let marker = buffer[p]
                var run = 1
                while p + run < trimmedEnd && buffer[p + run] == marker {
                    run += 1
                }
                if run >= 3 && hasNewline {
                    fenceMarker = marker
                    fenceLen = run
                }
            } else if trimmedLen >= 2 && buffer[p] == 0x24 && buffer[p + 1] == 0x24 {
                let isSingleLine = trimmedLen >= 4
                    && buffer[trimmedEnd - 2] == 0x24
                    && buffer[trimmedEnd - 1] == 0x24
                if !isSingleLine && hasNewline {
                    insideMath = true
                }
            }

            sawBlankSinceLastNonBlank = false
            lastNonBlankEnd = lineContentEnd
            hasNonBlankInCurrentChunk = true
        }

        return splits
    }

    private static func isListMarkerLine(
        in buffer: UnsafeBufferPointer<UInt8>,
        start: Int,
        end: Int
    ) -> Bool {
        guard start < end else { return false }
        let first = buffer[start]
        if first == 0x2D || first == 0x2A || first == 0x2B { // '-', '*', '+'
            if start + 1 < end {
                let next = buffer[start + 1]
                return next == 0x20 || next == 0x09
            }
            return false
        }
        if first >= 0x30 && first <= 0x39 {
            var idx = start + 1
            while idx < end && idx - start < 9 && buffer[idx] >= 0x30 && buffer[idx] <= 0x39 {
                idx += 1
            }
            if idx + 1 < end {
                let delim = buffer[idx]
                let after = buffer[idx + 1]
                return (delim == 0x2E || delim == 0x29) && (after == 0x20 || after == 0x09)
            }
        }
        return false
    }

    private static func containsReferenceLinkDefinition(
        in buffer: UnsafeBufferPointer<UInt8>,
        from startOffset: Int
    ) -> Bool {
        let count = buffer.count
        var i = max(0, startOffset)
        while i < count {
            var p = i
            var spaces = 0
            while p < count && spaces < 3 && buffer[p] == 0x20 {
                spaces += 1
                p += 1
            }
            if p < count && buffer[p] == 0x5B { // '['
                var q = p + 1
                while q < count && buffer[q] != 0x0A && buffer[q] != 0x0D {
                    if buffer[q] == 0x5D && q + 1 < count && buffer[q + 1] == 0x3A { // "]:"
                        return true
                    }
                    q += 1
                }
            }
            while i < count && buffer[i] != 0x0A && buffer[i] != 0x0D {
                i += 1
            }
            while i < count && (buffer[i] == 0x0A || buffer[i] == 0x0D) {
                i += 1
            }
        }
        return false
    }
}

@MainActor
private final class ChatStableStreamingMarkdownController: ObservableObject {
    struct FrozenChunk: Identifiable, Equatable {
        let id: String
        let text: String
        let startUTF8Offset: Int
        let endUTF8Offset: Int
        let renderable: SwiftStreamingMarkdown.RenderableDocument
    }

    struct Resolution {
        let frozenChunks: [FrozenChunk]
        let tailChunkID: String
        let tailRenderable: SwiftStreamingMarkdown.RenderableDocument?
        let suppressesInitialFade: Bool

        var hasAnyRenderable: Bool {
            !frozenChunks.isEmpty || tailRenderable != nil
        }

        var hasNonEmptyRenderable: Bool {
            !frozenChunks.isEmpty
                || (tailRenderable != nil && tailRenderable != SwiftStreamingMarkdown.RenderableDocument.empty)
        }
    }

    struct RenderSnapshot: Equatable {
        let frozenChunks: [FrozenChunk]
        let tailChunkID: String
        let tailStartUTF8Offset: Int
        let tailText: String
        let tailRenderable: SwiftStreamingMarkdown.RenderableDocument

        static func single(_ renderable: SwiftStreamingMarkdown.RenderableDocument, text: String) -> RenderSnapshot {
            RenderSnapshot(
                frozenChunks: [],
                tailChunkID: "chunk-0",
                tailStartUTF8Offset: 0,
                tailText: text,
                tailRenderable: renderable
            )
        }

        var isEmpty: Bool {
            frozenChunks.isEmpty && tailRenderable == SwiftStreamingMarkdown.RenderableDocument.empty
        }
    }

    private struct RenderSignature: Hashable {
        let visualConfigHash: Int
        let speculative: Bool
    }

    private struct RenderableCacheKey: Hashable {
        let text: String
        let signature: RenderSignature
    }

    private struct IdentityCacheKey: Hashable {
        let identity: String
        let visualConfigHash: Int
    }

    private struct IdentityCacheEntry {
        let text: String
        let signature: RenderSignature
        let snapshot: RenderSnapshot
    }

    static func chunkNamespace(base: String?, chunkID: String) -> String? {
        guard let base else { return nil }
        return chunkID == "chunk-0" ? base : "\(base)::\(chunkID)"
    }

    private static var renderableCache: [RenderableCacheKey: RenderSnapshot] = [:]
    private static var renderableCacheOrder: [RenderableCacheKey] = []
    private static let renderableCacheLimit = 24
    private static var identityCache: [IdentityCacheKey: IdentityCacheEntry] = [:]
    private static var identityCacheOrder: [IdentityCacheKey] = []
    // 长篇(小说/长对话)可有上百个段落 block。完成态重挂载/LOD 翻转时,只要 identity
    // 缓存还持有该段落的 renderable,resolution 就返回 suppressesInitialFade=true,不再
    // 重新淡入(闪烁)。64 会让靠前的段落在后续解析中被挤出 → 完成时重新淡入;提到 256
    // 让整篇已完成段落基本都能命中,消除完成瞬间的整屏闪烁。
    private static let identityCacheLimit = 256
    private static var visualConfigHashCache: [SwiftStreamingMarkdown.MarkdownRenderConfig: Int] = [:]
    private static let lightTraitCollection = UITraitCollection(userInterfaceStyle: .light)

    static func clearMemoryCache(preservingMessageIDs ids: Set<String>) {
        // Block identities extend the message namespace with colon-delimited part/segment IDs.
        // Keep both lookup paths, so a live row can remount with its exact rendered prefix.
        let namespaces = Set(ids.map { $0.lowercased() })
        identityCache = identityCache.filter { key, _ in
            guard !namespaces.isEmpty else { return false }
            let identity = key.identity.lowercased()
            return namespaces.contains(identity) || identity.indices.contains { index in
                identity[index] == ":" && namespaces.contains(String(identity[..<index]))
            }
        }
        identityCacheOrder.removeAll { identityCache[$0] == nil }
        let protected = Set(identityCache.values.map {
            RenderableCacheKey(text: $0.text, signature: $0.signature)
        })
        renderableCache = renderableCache.filter { protected.contains($0.key) }
        renderableCacheOrder.removeAll { renderableCache[$0] == nil }
        visualConfigHashCache.removeAll()
    }

    @Published private(set) var revision = 0
    let tailSink = SwiftStreamingMarkdown.MarkdownStreamingTailSink()
    private weak var tailCoordinator: ChatStreamingTailCoordinator?
    private var readinessMessageID: String?
    private var segmentedEntranceNamespace: String?
    private var segmentedCardEntranceKey: String?
    private var renderedText: String?
    private var renderedSnapshot: RenderSnapshot?
    private var renderedSignature: RenderSignature?
    private var restoredFromCache = false
    private var frozenPrefixHeadCheckpoint: [UInt8] = []
    private var frozenPrefixTailCheckpoint: [UInt8] = []
    private var cachedFrozenConfig: (visualHash: Int, config: SwiftStreamingMarkdown.MarkdownRenderConfig)?
    private var pendingParse: (
        text: String,
        config: SwiftStreamingMarkdown.MarkdownRenderConfig,
        cacheIdentity: String?,
        preservesRenderedTable: Bool
    )?
    private var parseTask: Task<Void, Never>?
    private var throttleSleepTask: Task<Void, Never>?
    private var parseTaskGeneration: UInt64 = 0
    private var lastLiveParseAt = Date.distantPast
    private(set) var canceledInFlightParseCountForTesting = 0
    #if DEBUG
    private(set) var totalParsedUTF8BytesForTesting = 0
    private(set) var lastParsedTailUTF8BytesForTesting = 0
    #endif

    deinit {
        throttleSleepTask?.cancel()
        parseTask?.cancel()
    }

    func frozenConfig(
        for config: SwiftStreamingMarkdown.MarkdownRenderConfig,
        visualConfigHash: Int
    ) -> SwiftStreamingMarkdown.MarkdownRenderConfig {
        if !config.shouldAnimateText && !config.animatesAppendedTailAsUnit {
            return config
        }
        if let cached = cachedFrozenConfig, cached.visualHash == visualConfigHash {
            return cached.config
        }
        let built = config
            .withShouldAnimateText(value: false)
            .withAnimatesAppendedTailAsUnit(value: false)
        cachedFrozenConfig = (visualConfigHash, built)
        return built
    }

    func hasRendered(_ text: String) -> Bool {
        guard let renderedText, renderedText.utf16.count == text.utf16.count else { return false }
        return renderedText == text
    }

    func renderable(
        for text: String,
        config: SwiftStreamingMarkdown.MarkdownRenderConfig
    ) -> SwiftStreamingMarkdown.RenderableDocument? {
        resolution(for: text, config: config, cacheIdentity: nil).tailRenderable
    }

    func resolution(
        for text: String,
        config: SwiftStreamingMarkdown.MarkdownRenderConfig,
        visualConfigHash: Int? = nil,
        cacheIdentity: String?,
        preservesRenderedTable: Bool = false
    ) -> Resolution {
        let signature = RenderSignature(
            visualConfigHash: visualConfigHash ?? Self.cachedVisualConfigHash(for: config),
            speculative: config.shouldAnimateText
        )
        // 完全匹配:返回最新解析结果。utf16.count 先行短路,避免流式期每次
        // body 求值都对不等长文本做 O(n) 字符串比较。
        if let renderedSignature,
           renderedSignature.visualConfigHash == signature.visualConfigHash,
           let rendered = renderedText,
           let snapshot = renderedSnapshot,
           rendered.utf16.count == text.utf16.count,
           rendered == text {
            return Resolution(
                frozenChunks: snapshot.frozenChunks,
                tailChunkID: snapshot.tailChunkID,
                tailRenderable: snapshot.tailRenderable,
                suppressesInitialFade: restoredFromCache || renderedSignature.speculative != signature.speculative
            )
        }
        if let renderedSignature,
           renderedSignature.visualConfigHash == signature.visualConfigHash,
           let renderedText,
           let snapshot = renderedSnapshot,
           !renderedText.isEmpty,
           // Partial table rows contain synthetic closing pipes/empty cells. The
           // next delta rewrites that suffix, so it is not an append-only prefix.
           // Keep this table visible until its replacement has finished parsing.
           preservesRenderedTable || Self.hasPrefixFast(text, prefix: renderedText) {
            return Resolution(
                frozenChunks: snapshot.frozenChunks,
                tailChunkID: snapshot.tailChunkID,
                tailRenderable: snapshot.tailRenderable,
                suppressesInitialFade: false
            )
        }
        if let cacheIdentity,
           let cached = Self.cachedIdentitySnapshot(
            for: cacheIdentity,
            text: text,
            signature: signature,
            preservesRenderedTable: preservesRenderedTable
           ) {
            return Resolution(
                frozenChunks: cached.frozenChunks,
                tailChunkID: cached.tailChunkID,
                tailRenderable: cached.tailRenderable,
                suppressesInitialFade: true
            )
        }
        if let cached = Self.cachedSnapshot(for: text, config: config) {
            return Resolution(
                frozenChunks: cached.frozenChunks,
                tailChunkID: cached.tailChunkID,
                tailRenderable: cached.tailRenderable,
                suppressesInitialFade: true
            )
        }
        return Resolution(
            frozenChunks: [],
            tailChunkID: "chunk-0",
            tailRenderable: nil,
            suppressesInitialFade: false
        )
    }

    func scheduleParse(
        text: String,
        config: SwiftStreamingMarkdown.MarkdownRenderConfig,
        cacheIdentity: String? = nil,
        tailCoordinator: ChatStreamingTailCoordinator? = nil,
        readinessMessageID: String? = nil,
        segmentedEntranceNamespace: String? = nil,
        segmentedCardEntranceKey: String? = nil,
        preservesRenderedTable: Bool = false
    ) {
        ChatRenderProbe.record("md-schedule")
        self.tailCoordinator = tailCoordinator
        self.readinessMessageID = readinessMessageID
        self.segmentedEntranceNamespace = segmentedEntranceNamespace
        self.segmentedCardEntranceKey = segmentedCardEntranceKey
        if (readinessMessageID != nil || segmentedCardEntranceKey != nil),
           !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let resolved = resolution(
                for: text,
                config: config,
                cacheIdentity: cacheIdentity,
                preservesRenderedTable: preservesRenderedTable
            )
            if resolved.hasNonEmptyRenderable {
                publishSegmentedReadiness(
                    frozenChunks: resolved.frozenChunks,
                    tailChunkID: resolved.tailChunkID,
                    tailRenderable: resolved.tailRenderable
                )
            }
        }
        if let tailCoordinator {
            tailCoordinator.bindSink(tailSink)
            tailSink.updateStreamingConfig(
                shouldAnimateText: config.shouldAnimateText,
                appendsTailFadeAsUnit: config.animatesAppendedTailAsUnit,
                gatesHeightByLineCount: config.shouldAnimateText
            )
        } else {
            tailSink.configureTarget(
                contents: nil,
                shouldAnimateText: false,
                appendsTailFadeAsUnit: false,
                gatesHeightByLineCount: false
            )
        }
        pendingParse = (text, config, cacheIdentity, preservesRenderedTable)
        if !config.shouldAnimateText {
            // Wake any throttle sleep immediately when transitioning to non-animated
            // final state, but never cancel an in-flight `parseNow` computation.
            throttleSleepTask?.cancel()
        }
        startPendingAnimatedParseIfNeeded()
    }

    private func syncStreamingTail(
        text: String,
        tailRenderable: SwiftStreamingMarkdown.RenderableDocument,
        config: SwiftStreamingMarkdown.MarkdownRenderConfig
    ) {
        let gatesHeight = tailCoordinator != nil && config.shouldAnimateText
        let targetContents = tailCoordinator != nil ? tailRenderable.trailingAppendableAttributedContent : nil
        tailSink.configureTarget(
            contents: targetContents,
            shouldAnimateText: config.shouldAnimateText,
            appendsTailFadeAsUnit: config.animatesAppendedTailAsUnit,
            gatesHeightByLineCount: gatesHeight
        )
        if let tailCoordinator, targetContents != nil {
            tailCoordinator.bindSink(tailSink)
            tailCoordinator.didSyncRenderedText(text)
        } else {
            tailCoordinator?.invalidateSync()
        }
    }

    private func startPendingAnimatedParseIfNeeded() {
        guard parseTask == nil, pendingParse != nil else { return }
        parseTaskGeneration &+= 1
        let generation = parseTaskGeneration
        parseTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.parseTaskGeneration == generation {
                    self.parseTask = nil
                    self.startPendingAnimatedParseIfNeeded()
                }
            }
            while !Task.isCancelled {
                guard let next = self.pendingParse else { return }
                self.pendingParse = nil

                if next.config.shouldAnimateText {
                    let elapsed = Date().timeIntervalSince(self.lastLiveParseAt)
                    let liveParseInterval = self.liveParseInterval(for: next.text)
                    if elapsed < liveParseInterval {
                        let delay = UInt64((liveParseInterval - elapsed) * 1_000_000_000)
                        let sleepTask = Task<Void, Never> {
                            _ = try? await Task.sleep(nanoseconds: delay)
                        }
                        self.throttleSleepTask = sleepTask
                        await sleepTask.value
                        self.throttleSleepTask = nil
                        guard !Task.isCancelled else { return }
                    }
                }

                self.lastLiveParseAt = Date()
                let target = self.pendingParse ?? next
                self.pendingParse = nil
                await self.parseNow(
                    text: target.text,
                    config: target.config,
                    cacheIdentity: target.cacheIdentity,
                    preservesRenderedTable: target.preservesRenderedTable
                )
            }
        }
    }

    private func liveParseInterval(for text: String) -> TimeInterval {
        Self.liveParseInterval(
            utf16Length: text.utf16.count,
            isTable: ChatStreamingMarkdownBlockParser.startsWithTable(in: text)
        )
    }

    /// 表格越大发布越慢,降低整表布局产生 79ms 级主线程卡顿的频率(P1-5 止血)。
    /// 根因(增量表格布局)在 vendor 侧,这里只是频域降频;<12K 档位保持原值,
    /// 只给超大表格新增 0.5s 档。
    static func liveParseInterval(utf16Length length: Int, isTable: Bool) -> TimeInterval {
        // 普通文本已经经过 coordinator 的 48ms snapshot gate。这里不能再加
        // 独立定时门：两个窗口错相时会把可见高度更新合并到约 132ms，表现为
        // 累计数行后整段上跳。解析仍由 single-flight/latest-wins 自然背压。
        guard isTable else { return 0 }
        if length < 1_200 {
            return 0.12
        }
        if length < 4_000 {
            return 0.20
        }
        if length < 12_000 {
            return 0.32
        }
        return 0.5
    }

    private static func parseDurationBucket(_ ms: Double) -> String {
        if ms < 1.0 { return "md-parse-ms:<1" }
        if ms < 4.0 { return "md-parse-ms:1-4" }
        if ms < 8.0 { return "md-parse-ms:4-8" }
        if ms < 16.0 { return "md-parse-ms:8-16" }
        if ms < 32.0 { return "md-parse-ms:16-32" }
        return "md-parse-ms:>=32"
    }

    private func parseNow(
        text: String,
        config: SwiftStreamingMarkdown.MarkdownRenderConfig,
        cacheIdentity: String?,
        preservesRenderedTable: Bool
    ) async {
        // S3: 流式场景(shouldAnimateText=true)启用 speculativeRewrite,
        // 让 PartialTableMarkupPostParsingRewriter/PartialStrongMarkupPostParsingRewriter 生效,
        // 半截表格/未闭合强调不会渲染成乱码,而是降级成段落,等后续 delta 补齐再升级。
        let animate = config.shouldAnimateText
        let signature = Self.renderSignature(for: config)
        if renderedSignature == signature, renderedText == text {
            if let snapshot = renderedSnapshot {
                if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !snapshot.isEmpty {
                    publishSegmentedReadiness(
                        frozenChunks: snapshot.frozenChunks,
                        tailChunkID: snapshot.tailChunkID,
                        tailRenderable: snapshot.tailRenderable
                    )
                }
                syncStreamingTail(text: text, tailRenderable: snapshot.tailRenderable, config: config)
            }
            return
        }
        // Only remounts need a static lookup; an active stream already owns its
        // newest result and should not hash the growing text on every parse.
        let cached = renderedText == nil ? Self.cachedExactSnapshot(
            for: text,
            signature: signature,
            cacheIdentity: cacheIdentity
        ) : nil
        let nextSnapshot: RenderSnapshot
        let parseStartWall = CACurrentMediaTime()
        if let cached {
            nextSnapshot = cached
            ChatPerfTrace.event("MarkdownCacheHit")
            ChatRenderProbe.record("md-parse-ms:cache-hit")
        } else {
            #if DEBUG
            if !config.coalescesAdjacentTextBlocks,
               !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               let gate = ChatSegmentedBubbleReadiness.prewarmGateForTesting {
                await gate()
            }
            #endif

            // Determine whether existing frozen prefix chunks are still valid for `text`.
            let canKeepExistingFrozen: Bool
            if let existing = renderedSnapshot,
               renderedSignature?.visualConfigHash == signature.visualConfigHash,
               !preservesRenderedTable {
                canKeepExistingFrozen = existing.tailStartUTF8Offset == 0
                    || frozenPrefixMatches(in: text, offset: existing.tailStartUTF8Offset)
            } else {
                canKeepExistingFrozen = false
            }

            let baseFrozenChunks = canKeepExistingFrozen ? (renderedSnapshot?.frozenChunks ?? []) : []
            let baseTailStart = canKeepExistingFrozen ? (renderedSnapshot?.tailStartUTF8Offset ?? 0) : 0
            let previousTailText = canKeepExistingFrozen ? renderedSnapshot?.tailText : nil
            let previousTailRenderable = canKeepExistingFrozen ? renderedSnapshot?.tailRenderable : nil
            let previousSpeculative = canKeepExistingFrozen ? renderedSignature?.speculative : nil
            let previousRenderedEndUTF8 = (canKeepExistingFrozen && previousTailText != nil)
                ? (baseTailStart + previousTailText!.utf8.count)
                : 0

            let freezeBudget = config.coalescesAdjacentTextBlocks
                ? ChatStableStreamingMarkdownPrefixSplitter.liveFreezeChunkBytes
                : ChatStableStreamingMarkdownPrefixSplitter.segmentedFreezeChunkBytes
            let pendingSplits: [ChatStableStreamingMarkdownPrefixSplitter.SplitSlice] = preservesRenderedTable
                ? []
                : ChatStableStreamingMarkdownPrefixSplitter.nextFreezeSplits(
                    in: text,
                    tailStartUTF8Offset: baseTailStart,
                    minimumChunkBytes: freezeBudget,
                    minimumSplitEndUTF8Offset: previousRenderedEndUTF8
                )

            let frozenChunkConfig = frozenConfig(for: config, visualConfigHash: signature.visualConfigHash)
            let parsedOutcome = await Task.detached(priority: .userInitiated) { () -> (
                snapshot: RenderSnapshot,
                parsedBytes: Int,
                tailBytes: Int
            ) in
                let parser = SwiftStreamingMarkdown.MarkdownParserImpl()
                var utf8Source = text
                utf8Source.makeContiguousUTF8()
                let utf8 = utf8Source.utf8
                let utf8Start = utf8.startIndex
                let utf8Count = utf8.count
                func slice(_ start: Int, _ end: Int) -> String {
                    guard start < end, end <= utf8Count else { return "" }
                    let lo = utf8.index(utf8Start, offsetBy: start)
                    let hi = utf8.index(utf8Start, offsetBy: end)
                    return String(utf8Source[lo..<hi])
                }

                var updatedFrozen = baseFrozenChunks
                var currentTailStart = baseTailStart
                var totalBytesParsed = 0

                if !pendingSplits.isEmpty {
                    let closedOption = SwiftStreamingMarkdown.MarkdownParseOption(
                        speculativeRewrite: false,
                        repairsRejectedStrongEmphasis: true
                    )
                    for split in pendingSplits {
                        let chunkText = slice(split.startUTF8Offset, split.endUTF8Offset)
                        let chunkID = "chunk-\(updatedFrozen.count)"
                        let chunkRenderable: SwiftStreamingMarkdown.RenderableDocument
                        if split.startUTF8Offset == baseTailStart,
                           previousSpeculative == false,
                           previousTailText == chunkText,
                           let existingTail = previousTailRenderable {
                            chunkRenderable = existingTail
                        } else {
                            totalBytesParsed += chunkText.utf8.count
                            let parsedChunk = await ChatPerfTrace.measure("MarkdownParse", count: { chunkText.utf16.count }) {
                                await parser.parse(text: chunkText, option: closedOption)
                            }
                            let convertedChunk = await ChatPerfTrace.measure("MarkdownConvert", count: { chunkText.utf16.count }) {
                                await SwiftStreamingMarkdown.RenderableDocument(
                                    document: parsedChunk.document,
                                    config: frozenChunkConfig
                                )
                            }
                            if split.startUTF8Offset == baseTailStart, let existingTail = previousTailRenderable {
                                chunkRenderable = convertedChunk.reusingUnchangedPrefix(from: existingTail)
                            } else {
                                chunkRenderable = convertedChunk
                            }
                        }
                        updatedFrozen.append(FrozenChunk(
                            id: chunkID,
                            text: chunkText,
                            startUTF8Offset: split.startUTF8Offset,
                            endUTF8Offset: split.endUTF8Offset,
                            renderable: chunkRenderable
                        ))
                        currentTailStart = split.nextStartUTF8Offset
                    }
                }

                let tailText = currentTailStart == 0 ? utf8Source : slice(currentTailStart, utf8Count)
                let tailBytes = tailText.utf8.count
                let tailOption = SwiftStreamingMarkdown.MarkdownParseOption(
                    speculativeRewrite: animate,
                    repairsRejectedStrongEmphasis: true
                )
                totalBytesParsed += tailBytes
                let tailResult = await ChatPerfTrace.measure("MarkdownParse", count: { tailText.utf16.count }) {
                    await parser.parse(text: tailText, option: tailOption)
                }
                let convertedTail = await ChatPerfTrace.measure("MarkdownConvert", count: { tailText.utf16.count }) {
                    await SwiftStreamingMarkdown.RenderableDocument(
                        document: tailResult.document,
                        config: config
                    )
                }
                let finalTailRenderable: SwiftStreamingMarkdown.RenderableDocument
                if currentTailStart == baseTailStart, let existingTail = previousTailRenderable {
                    finalTailRenderable = convertedTail.reusingUnchangedPrefix(from: existingTail)
                } else {
                    finalTailRenderable = convertedTail
                }
                let snapshot = RenderSnapshot(
                    frozenChunks: updatedFrozen,
                    tailChunkID: "chunk-\(updatedFrozen.count)",
                    tailStartUTF8Offset: currentTailStart,
                    tailText: tailText,
                    tailRenderable: finalTailRenderable
                )
                return (snapshot, totalBytesParsed, tailBytes)
            }.value

            nextSnapshot = parsedOutcome.snapshot
            #if DEBUG
            totalParsedUTF8BytesForTesting += parsedOutcome.parsedBytes
            lastParsedTailUTF8BytesForTesting = parsedOutcome.tailBytes
            #endif
            let parseElapsedMs = (CACurrentMediaTime() - parseStartWall) * 1000.0
            ChatRenderProbe.record(Self.parseDurationBucket(parseElapsedMs))
            ChatRenderProbe.recordSlowUs("us:md-parse", elapsedUs: Int((parseElapsedMs * 1000.0).rounded()), thresholdUs: 500)
        }
        guard !Task.isCancelled else { return }
        let hasNonEmptyRenderable = !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !nextSnapshot.isEmpty
        guard renderedText != text || renderedSignature != signature || renderedSnapshot != nextSnapshot else {
            if hasNonEmptyRenderable {
                publishSegmentedReadiness(
                    frozenChunks: nextSnapshot.frozenChunks,
                    tailChunkID: nextSnapshot.tailChunkID,
                    tailRenderable: nextSnapshot.tailRenderable
                )
            }
            syncStreamingTail(text: text, tailRenderable: nextSnapshot.tailRenderable, config: config)
            return
        }
        ChatPerfTrace.measure("MarkdownPublish", count: { text.utf16.count }) {
            renderedText = text
            renderedSnapshot = nextSnapshot
            renderedSignature = signature
            restoredFromCache = cached != nil
            captureFrozenPrefixCheckpoints(in: text, offset: nextSnapshot.tailStartUTF8Offset)
            if let cacheIdentity {
                Self.storeIdentitySnapshot(
                    nextSnapshot,
                    for: cacheIdentity,
                    text: text,
                    signature: signature
                )
                if !config.shouldAnimateText {
                    Self.storeCachedSnapshot(nextSnapshot, for: text, config: config)
                }
            } else {
                Self.storeCachedSnapshot(nextSnapshot, for: text, config: config)
            }
            syncStreamingTail(text: text, tailRenderable: nextSnapshot.tailRenderable, config: config)
            if hasNonEmptyRenderable {
                publishSegmentedReadiness(
                    frozenChunks: nextSnapshot.frozenChunks,
                    tailChunkID: nextSnapshot.tailChunkID,
                    tailRenderable: nextSnapshot.tailRenderable
                )
            }
            revision &+= 1
        }
    }

    private func captureFrozenPrefixCheckpoints(in text: String, offset: Int) {
        guard offset > 0 else {
            frozenPrefixHeadCheckpoint.removeAll(keepingCapacity: true)
            frozenPrefixTailCheckpoint.removeAll(keepingCapacity: true)
            return
        }
        let utf8 = text.utf8
        guard offset <= utf8.count else {
            frozenPrefixHeadCheckpoint.removeAll(keepingCapacity: true)
            frozenPrefixTailCheckpoint.removeAll(keepingCapacity: true)
            return
        }
        let headLen = min(offset, 16)
        frozenPrefixHeadCheckpoint = Array(utf8.prefix(headLen))
        let tailLen = min(offset, 32)
        let boundary = utf8.index(utf8.startIndex, offsetBy: offset)
        let tailStart = utf8.index(boundary, offsetBy: -tailLen)
        frozenPrefixTailCheckpoint = Array(utf8[tailStart..<boundary])
    }

    private func frozenPrefixMatches(in text: String, offset: Int) -> Bool {
        guard offset > 0 else { return true }
        let utf8 = text.utf8
        guard utf8.count >= offset else { return false }
        if !frozenPrefixHeadCheckpoint.isEmpty,
           !utf8.prefix(frozenPrefixHeadCheckpoint.count).elementsEqual(frozenPrefixHeadCheckpoint) {
            return false
        }
        if !frozenPrefixTailCheckpoint.isEmpty {
            let boundary = utf8.index(utf8.startIndex, offsetBy: offset)
            let tailStart = utf8.index(boundary, offsetBy: -frozenPrefixTailCheckpoint.count)
            if !utf8[tailStart..<boundary].elementsEqual(frozenPrefixTailCheckpoint) {
                return false
            }
        }
        return true
    }

    private func preclaimInitialCardBlocksIfNeeded(
        frozenChunks: [FrozenChunk],
        tailChunkID: String,
        tailRenderable: SwiftStreamingMarkdown.RenderableDocument?
    ) {
        guard let namespace = segmentedEntranceNamespace,
              let cardKey = segmentedCardEntranceKey,
              SwiftStreamingMarkdown.MarkdownSegmentedBlockEntranceRegistry.claim("initial-card:\(cardKey)") else {
            return
        }
        for chunk in frozenChunks {
            if let chunkNS = Self.chunkNamespace(base: namespace, chunkID: chunk.id) {
                for blockID in chunk.renderable.topLevelBlockIDs {
                    SwiftStreamingMarkdown.MarkdownSegmentedBlockEntranceRegistry.claim("\(chunkNS)::\(blockID)")
                }
            }
        }
        if let tailRenderable,
           let tailNS = Self.chunkNamespace(base: namespace, chunkID: tailChunkID) {
            for blockID in tailRenderable.topLevelBlockIDs {
                SwiftStreamingMarkdown.MarkdownSegmentedBlockEntranceRegistry.claim("\(tailNS)::\(blockID)")
            }
        }
    }

    private func publishSegmentedReadiness(
        frozenChunks: [FrozenChunk],
        tailChunkID: String,
        tailRenderable: SwiftStreamingMarkdown.RenderableDocument?
    ) {
        preclaimInitialCardBlocksIfNeeded(
            frozenChunks: frozenChunks,
            tailChunkID: tailChunkID,
            tailRenderable: tailRenderable
        )
        if let segmentedCardEntranceKey {
            // The surrounding row can be held at height zero until this layout
            // is available. An inner geometry callback alone is too late there.
            ChatSegmentedBubbleReadiness.shared.markCardReady(segmentedCardEntranceKey)
        }
        ChatSegmentedBubbleReadiness.shared.markReady(messageID: readinessMessageID)
    }

    /// Returns `true` only when `text` contains no Markdown syntax triggers that would
    /// visually transform (e.g. headings, emphasis, lists, code, quotes, links, tables)
    /// when replaced by the asynchronously parsed `RenderableDocument`.
    static func isPlainTextSafeForPlaceholder(_ text: String) -> Bool {
        let nsText = text as NSString
        let length = nsText.length
        guard length > 0 else { return true }
        var atLineStart = true
        var leadingSpaces = 0
        var idx = 0
        while idx < length {
            let unit = nsText.character(at: idx)
            if unit == 0x0A || unit == 0x0D {
                atLineStart = true
                leadingSpaces = 0
                idx += 1
                continue
            }
            switch unit {
            case 0x23, 0x3E: // # headings, > quotes
                if atLineStart { return false }
            case 0x24, // $
                 0x2A, // *
                 0x3C, // <
                 0x5B, // [
                 0x5C, // \
                 0x5D, // ]
                 0x5F, // _
                 0x60, // `
                 0x7C, // |
                 0x7E: // ~
                return false
            default:
                break
            }
            if atLineStart {
                if unit == 0x20 {
                    leadingSpaces += 1
                    if leadingSpaces >= 4 { return false }
                    idx += 1
                    continue
                }
                if unit == 0x09 { return false }
                atLineStart = false
                // Setext heading and thematic-break marker lines.
                if (unit == 0x2D || unit == 0x3D) {
                    var end = idx + 1
                    while end < length, nsText.character(at: end) == unit {
                        end += 1
                    }
                    while end < length, nsText.character(at: end) == 0x20 || nsText.character(at: end) == 0x09 {
                        end += 1
                    }
                    if end == length || nsText.character(at: end) == 0x0A || nsText.character(at: end) == 0x0D {
                        return false
                    }
                }
                // Bullet list markers `- ` / `+ `
                if (unit == 0x2D || unit == 0x2B),
                   idx + 1 < length,
                   nsText.character(at: idx + 1) == 0x20 || nsText.character(at: idx + 1) == 0x09 {
                    return false
                }
                // Ordered list markers `1. ` / `1) `
                if unit >= 0x30 && unit <= 0x39 {
                    var digitEnd = idx + 1
                    while digitEnd < length, digitEnd - idx < 9 {
                        let c = nsText.character(at: digitEnd)
                        if c >= 0x30 && c <= 0x39 {
                            digitEnd += 1
                        } else {
                            break
                        }
                    }
                    if digitEnd + 1 < length {
                        let delim = nsText.character(at: digitEnd)
                        let after = nsText.character(at: digitEnd + 1)
                        if (delim == 0x2E || delim == 0x29) && (after == 0x20 || after == 0x09) {
                            return false
                        }
                    }
                }
            }
            idx += 1
        }
        return true
    }

    // Display reuse allows an older prefix or speculative result. Skipping parsing
    // requires the same full text and parse mode, including after a row remounts.
    private static func cachedExactSnapshot(
        for text: String,
        signature: RenderSignature,
        cacheIdentity: String?
    ) -> RenderSnapshot? {
        if let cacheIdentity,
           let entry = identityCache[IdentityCacheKey(
            identity: cacheIdentity,
            visualConfigHash: signature.visualConfigHash
           )],
           entry.signature == signature,
           entry.text == text {
            return entry.snapshot
        }
        return renderableCache[RenderableCacheKey(text: text, signature: signature)]
    }

    private static func cachedSnapshot(
        for text: String,
        config: SwiftStreamingMarkdown.MarkdownRenderConfig
    ) -> RenderSnapshot? {
        let signature = renderSignature(for: config)
        let exactKey = RenderableCacheKey(
            text: text,
            signature: signature
        )
        if let exact = renderableCache[exactKey] {
            if let index = renderableCacheOrder.lastIndex(of: exactKey) {
                renderableCacheOrder.remove(at: index)
                renderableCacheOrder.append(exactKey)
            }
            return exact
        }
        return renderableCacheOrder.reversed().lazy.compactMap { key -> RenderSnapshot? in
            guard key.signature.visualConfigHash == signature.visualConfigHash,
                  text.hasPrefix(key.text),
                  !key.text.isEmpty else { return nil }
            return renderableCache[key]
        }.first
    }

    private static func storeCachedSnapshot(
        _ snapshot: RenderSnapshot,
        for text: String,
        config: SwiftStreamingMarkdown.MarkdownRenderConfig
    ) {
        let key = RenderableCacheKey(
            text: text,
            signature: renderSignature(for: config)
        )
        if renderableCache[key] == nil {
            renderableCacheOrder.append(key)
        }
        renderableCache[key] = snapshot
        while renderableCacheOrder.count > renderableCacheLimit {
            let removed = renderableCacheOrder.removeFirst()
            renderableCache.removeValue(forKey: removed)
        }
    }

    private static func cachedIdentitySnapshot(
        for identity: String,
        text: String,
        signature: RenderSignature,
        preservesRenderedTable: Bool = false
    ) -> RenderSnapshot? {
        let key = IdentityCacheKey(identity: identity, visualConfigHash: signature.visualConfigHash)
        guard let entry = identityCache[key] else { return nil }
        if preservesRenderedTable || (entry.text.utf16.count == text.utf16.count && entry.text == text) {
            return entry.snapshot
        }
        guard !entry.text.isEmpty,
              text.utf16.count >= entry.text.utf16.count,
              text.hasPrefix(entry.text) else {
            return nil
        }
        return entry.snapshot
    }

    private static func storeIdentitySnapshot(
        _ snapshot: RenderSnapshot,
        for identity: String,
        text: String,
        signature: RenderSignature
    ) {
        let key = IdentityCacheKey(identity: identity, visualConfigHash: signature.visualConfigHash)
        if identityCache[key] != nil {
            identityCacheOrder.removeAll { $0 == key }
        }
        identityCache[key] = IdentityCacheEntry(text: text, signature: signature, snapshot: snapshot)
        identityCacheOrder.append(key)
        while identityCacheOrder.count > identityCacheLimit {
            let removed = identityCacheOrder.removeFirst()
            identityCache.removeValue(forKey: removed)
        }
    }

    private static func renderSignature(
        for config: SwiftStreamingMarkdown.MarkdownRenderConfig
    ) -> RenderSignature {
        RenderSignature(
            visualConfigHash: cachedVisualConfigHash(for: config),
            speculative: config.shouldAnimateText
        )
    }

    static func cachedVisualConfigHash(for config: SwiftStreamingMarkdown.MarkdownRenderConfig) -> Int {
        if let cached = visualConfigHashCache[config] {
            return cached
        }
        let computed = visualConfigHash(for: config)
        if visualConfigHashCache.count >= 16 {
            visualConfigHashCache.removeAll(keepingCapacity: true)
        }
        visualConfigHashCache[config] = computed
        return computed
    }

    static func hasPrefixFast(_ text: String, prefix: String) -> Bool {
        let nsText = text as NSString
        let nsPrefix = prefix as NSString
        let prefixLen = nsPrefix.length
        let textLen = nsText.length
        guard textLen >= prefixLen else { return false }
        guard prefixLen > 0 else { return true }
        if prefixLen == textLen {
            return text == prefix
        }
        let nextUnit = nsText.character(at: prefixLen)
        let prevUnit = nsPrefix.character(at: prefixLen - 1)
        if (nextUnit < 0x80 && !(prevUnit == 0x0D && nextUnit == 0x0A)) ||
           (nextUnit >= 0x4E00 && nextUnit <= 0x9FFF && prevUnit != 0x200D) {
            return nsText.compare(
                prefix,
                options: .literal,
                range: NSRange(location: 0, length: prefixLen)
            ) == .orderedSame
        }
        return text.hasPrefix(prefix)
    }

    private static func visualConfigHash(for config: SwiftStreamingMarkdown.MarkdownRenderConfig) -> Int {
        // 动画类 flag 全部归一：visual hash 只反映非动画视觉，
        // 与「同 key 同渲染」的缓存契约对称。
        //
        // 不能直接哈希 config：生产 config 的色板是动态 UIColor(AmberTheme.*)，
        // 每次构建都是新实例，UIColor 的 hashValue 是实例身份哈希（实测同一
        // 主题构建三份实例得到三个不同的 hashValue）。流式与完成各走一次
        // config 构建（detection 的 configCache 按 key 各存一份实例），直接
        // 哈希会让 visualConfigHash 在完成瞬间失配 → 前缀/identity 缓存全部
        // 落空 → 已显示块退回 placeholder 闪帧（「完成后排版重排」的载体）。
        // 改为逐项枚举视觉输入并稳定哈希：颜色按固定 trait 解析后的分量哈希
        // （同一主题任意构建实例同值），字体/度量直接哈希。textContextMenu /
        // citationConfig 未被生产 builder 覆盖，始终是 default 的共享实例，
        // 跨实例稳定，无需枚举。
        var hasher = Hasher()
        hasher.combine(config.blockSpacing)
        hasher.combine(config.paragraphLineSpacing)
        hasher.combine(config.headingLineSpacing)
        hasher.combine(config.tableCellHorizontalPadding)
        hasher.combine(config.tableCellVerticalPadding)
        hasher.combine(config.listItemSpacing)
        hasher.combine(config.tableMaxColumnWidth)
        hasher.combine(config.unorderedListBulletWidth)
        hasher.combine(config.collapsesSoftBreaks)
        hasher.combine(config.coalescesAdjacentTextBlocks)
        hasher.combine(config.paragraphStyle.textFonts)
        // 字体跨实例相等且哈希稳定（UIFont 语义）。漏掉 tableStyle.textFonts
        // 会在未来 builder 单独改表格字体时静默复用旧 renderable。
        hasher.combine(config.tableStyle.textFonts)
        hasher.combine(config.blockQuoteStyle.textFonts)
        hasher.combine(config.orderedListStyle.textFonts)
        hasher.combine(config.headingStyle.h1Font)
        hasher.combine(config.headingStyle.h2Font)
        hasher.combine(config.headingStyle.h3Font)
        hasher.combine(config.headingStyle.h4Font)
        hasher.combine(config.headingStyle.h5Font)
        hasher.combine(config.headingStyle.h6Font)
        hasher.combine(config.inlineStyle.linkTextFont)
        hasher.combine(config.inlineStyle.codeTextFont)
        combineResolvedColor(config.paragraphStyle.textColor, into: &hasher)
        combineResolvedColor(config.blockQuoteStyle.textColor, into: &hasher)
        combineResolvedColor(config.headingStyle.textColor, into: &hasher)
        combineResolvedColor(config.orderedListStyle.textColor, into: &hasher)
        combineResolvedColor(config.tableStyle.headerTextColor, into: &hasher)
        combineResolvedColor(config.tableStyle.regularTextColor, into: &hasher)
        combineResolvedColor(config.tableStyle.headerBackgroundColor, into: &hasher)
        combineResolvedColor(config.tableStyle.borderColor, into: &hasher)
        combineResolvedColor(config.tableStyle.actionButtonColor, into: &hasher)
        combineResolvedColor(config.inlineStyle.boldTextColor, into: &hasher)
        combineResolvedColor(config.inlineStyle.linkTextColor, into: &hasher)
        combineResolvedColor(config.inlineStyle.codeTextColor, into: &hasher)
        combineResolvedColor(config.inlineStyle.codeBackgroundColor, into: &hasher)
        combineResolvedColor(config.inlineStyle.codeUnderlineColor, into: &hasher)
        return hasher.finalize()
    }

    /// 动态色按固定 trait 解析为静态色后哈希 RGBA 分量：同一主题任意构建
    /// 实例得到同一值（动态 UIColor 的 hashValue 是实例身份哈希，跨实例不稳）。
    private static func combineResolvedColor(_ color: UIColor, into hasher: inout Hasher) {
        let resolved = color.resolvedColor(with: lightTraitCollection)
        var red: CGFloat = 0
        var green: CGFloat = 0
        var blue: CGFloat = 0
        var alpha: CGFloat = 0
        if resolved.getRed(&red, green: &green, blue: &blue, alpha: &alpha) {
            hasher.combine(red)
            hasher.combine(green)
            hasher.combine(blue)
            hasher.combine(alpha)
        } else {
            // 非 RGB（如系统占位色）：静态色实例之间哈希稳定，直接兜底。
            hasher.combine(resolved.hashValue)
        }
    }

#if DEBUG
    var renderedTextForTesting: String? {
        renderedText
    }

    var frozenChunkCountForTesting: Int {
        renderedSnapshot?.frozenChunks.count ?? 0
    }

    func parseNowForTesting(
        text: String,
        config: SwiftStreamingMarkdown.MarkdownRenderConfig
    ) async {
        await parseNow(
            text: text,
            config: config,
            cacheIdentity: nil,
            preservesRenderedTable: false
        )
    }

    func seedRenderableForTesting(
        text: String,
        config: SwiftStreamingMarkdown.MarkdownRenderConfig,
        cacheIdentity: String? = nil
    ) {
        renderedText = text
        let renderable = SwiftStreamingMarkdown.RenderableDocument(plainText: text, config: config)
        let snapshot = RenderSnapshot.single(renderable, text: text)
        let signature = Self.renderSignature(for: config)
        renderedSnapshot = snapshot
        renderedSignature = signature
        if let cacheIdentity {
            Self.storeIdentitySnapshot(
                snapshot,
                for: cacheIdentity,
                text: text,
                signature: signature
            )
        }
    }

    static func resetRenderableCacheForTesting() {
        clearMemoryCache(preservingMessageIDs: [])
    }

    static func storeRenderableForTesting(
        text: String,
        config: SwiftStreamingMarkdown.MarkdownRenderConfig
    ) {
        let renderable = SwiftStreamingMarkdown.RenderableDocument(plainText: text, config: config)
        storeCachedSnapshot(
            RenderSnapshot.single(renderable, text: text),
            for: text,
            config: config
        )
    }

    static func hasCachedRenderableForTesting(
        text: String,
        config: SwiftStreamingMarkdown.MarkdownRenderConfig
    ) -> Bool {
        cachedSnapshot(for: text, config: config) != nil
    }

    static func storeIdentityRenderableForTesting(
        identity: String,
        text: String,
        config: SwiftStreamingMarkdown.MarkdownRenderConfig
    ) {
        let renderable = SwiftStreamingMarkdown.RenderableDocument(plainText: text, config: config)
        storeIdentitySnapshot(
            RenderSnapshot.single(renderable, text: text),
            for: identity,
            text: text,
            signature: renderSignature(for: config)
        )
    }

    static func hasCachedIdentityRenderableForTesting(
        identity: String,
        text: String,
        config: SwiftStreamingMarkdown.MarkdownRenderConfig
    ) -> Bool {
        cachedIdentitySnapshot(
            for: identity,
            text: text,
            signature: renderSignature(for: config)
        ) != nil
    }

    static func visualConfigHashForTesting(
        config: SwiftStreamingMarkdown.MarkdownRenderConfig
    ) -> Int {
        visualConfigHash(for: config)
    }
#endif
}

#if DEBUG
@MainActor
enum ChatStableStreamingMarkdownCacheTestSupport {
    static func reset() {
        ChatStableStreamingMarkdownController.resetRenderableCacheForTesting()
    }

    static func store(text: String, animate: Bool) {
        ChatStableStreamingMarkdownController.storeRenderableForTesting(
            text: text,
            config: SwiftStreamingMarkdown.MarkdownRenderConfig.default.withShouldAnimateText(value: animate)
        )
    }

    static func hasCachedRenderable(text: String, animate: Bool) -> Bool {
        ChatStableStreamingMarkdownController.hasCachedRenderableForTesting(
            text: text,
            config: SwiftStreamingMarkdown.MarkdownRenderConfig.default.withShouldAnimateText(value: animate)
        )
    }

    static func storeIdentity(identity: String, text: String, animate: Bool) {
        ChatStableStreamingMarkdownController.storeIdentityRenderableForTesting(
            identity: identity,
            text: text,
            config: SwiftStreamingMarkdown.MarkdownRenderConfig.default.withShouldAnimateText(value: animate)
        )
    }

    static func hasCachedIdentity(identity: String, text: String, animate: Bool) -> Bool {
        ChatStableStreamingMarkdownController.hasCachedIdentityRenderableForTesting(
            identity: identity,
            text: text,
            config: SwiftStreamingMarkdown.MarkdownRenderConfig.default.withShouldAnimateText(value: animate)
        )
    }
}

@MainActor
enum ChatStreamingMarkdownThrottleTestSupport {
    static func liveParseInterval(utf16Length: Int, isTable: Bool) -> TimeInterval {
        ChatStableStreamingMarkdownController.liveParseInterval(utf16Length: utf16Length, isTable: isTable)
    }

    static func blockPublishInterval(utf16Length: Int, isTableTail: Bool) -> TimeInterval {
        ChatStreamingMarkdownBlockController.publishInterval(utf16Length: utf16Length, isTableTail: isTableTail)
    }
}

@MainActor
enum ChatStableStreamingMarkdownControllerTestSupport {
    static func visualConfigHash(for config: SwiftStreamingMarkdown.MarkdownRenderConfig) -> Int {
        ChatStableStreamingMarkdownController.visualConfigHashForTesting(config: config)
    }

    static func isPlainTextSafeForPlaceholder(_ text: String) -> Bool {
        ChatStableStreamingMarkdownController.isPlainTextSafeForPlaceholder(text)
    }

    static func renderedTextAfterNonAnimatedThenAnimatedParse() async -> String? {
        let controller = ChatStableStreamingMarkdownController()
        let initialText = "initial completed text"
        let updatedText = "initial completed text with live delta"

        controller.scheduleParse(
            text: initialText,
            config: SwiftStreamingMarkdown.MarkdownRenderConfig.default.withShouldAnimateText(value: false)
        )
        guard await waitUntilRendered(initialText, by: controller) else {
            return controller.renderedTextForTesting
        }

        controller.scheduleParse(
            text: updatedText,
            config: SwiftStreamingMarkdown.MarkdownRenderConfig.default.withShouldAnimateText(value: true)
        )
        _ = await waitUntilRendered(updatedText, by: controller)
        return controller.renderedTextForTesting
    }

    static func renderedTextWhenAnimatedParseArrivesDuringNonAnimatedParse() async -> String? {
        let controller = ChatStableStreamingMarkdownController()
        let updatedText = "non-animated parse followed immediately by live delta"

        controller.scheduleParse(
            text: "non-animated parse",
            config: SwiftStreamingMarkdown.MarkdownRenderConfig.default.withShouldAnimateText(value: false)
        )
        controller.scheduleParse(
            text: updatedText,
            config: SwiftStreamingMarkdown.MarkdownRenderConfig.default.withShouldAnimateText(value: true)
        )

        _ = await waitUntilRendered(updatedText, by: controller)
        return controller.renderedTextForTesting
    }

    static func renderedTextAfterRapidNonAnimatedPrefixBurst() async -> String? {
        let controller = ChatStableStreamingMarkdownController()
        let config = SwiftStreamingMarkdown.MarkdownRenderConfig.default.withShouldAnimateText(value: false)
        var prefix = "尾段排空起点"
        for step in 1...12 {
            prefix += "，第\(step)拍增量"
            controller.scheduleParse(text: prefix, config: config)
        }
        _ = await waitUntilRendered(prefix, by: controller)
        return controller.renderedTextForTesting
    }

    static func hasStaleRenderable(
        renderedText: String,
        requestedText: String,
        preservesRenderedTable: Bool = false
    ) -> Bool {
        ChatStableStreamingMarkdownController.resetRenderableCacheForTesting()
        let controller = ChatStableStreamingMarkdownController()
        let config = SwiftStreamingMarkdown.MarkdownRenderConfig.default
            .withShouldAnimateText(value: true)
        controller.seedRenderableForTesting(text: renderedText, config: config)
        return controller.resolution(
            for: requestedText,
            config: config,
            cacheIdentity: nil,
            preservesRenderedTable: preservesRenderedTable
        ).hasAnyRenderable
    }

    static func instanceResolutionAfterSpeculativeModeChange() -> (
        hasRenderable: Bool,
        suppressesInitialFade: Bool
    ) {
        ChatStableStreamingMarkdownController.resetRenderableCacheForTesting()
        let controller = ChatStableStreamingMarkdownController()
        let streamingConfig = SwiftStreamingMarkdown.MarkdownRenderConfig.default
            .withShouldAnimateText(value: true)
        let completedConfig = streamingConfig.withShouldAnimateText(value: false)
        controller.seedRenderableForTesting(text: "same text", config: streamingConfig)
        let resolution = controller.resolution(
            for: "same text",
            config: completedConfig,
            cacheIdentity: nil
        )
        return (resolution.hasAnyRenderable, resolution.suppressesInitialFade)
    }

    /// 跨 speculative 模式复用是刻意取舍：完成瞬间即使文本停在未闭合语法
    /// （中断/超时终止），也先复用流式 renderable 保持画面连续，随后由
    /// scheduleParse 的非动画分支立即重解析纠正。此函数把该取舍固化为契约。
    static func instanceResolutionAfterSpeculativeModeChangeWithUnclosedMarkup() -> (
        hasRenderable: Bool,
        suppressesInitialFade: Bool
    ) {
        ChatStableStreamingMarkdownController.resetRenderableCacheForTesting()
        let controller = ChatStableStreamingMarkdownController()
        let streamingConfig = SwiftStreamingMarkdown.MarkdownRenderConfig.default
            .withShouldAnimateText(value: true)
        let unclosedText = "结尾停在未闭合的 **强调 与半截表格\n| 列一 | 列二 |\n|---|---|\n| 单元格 |"
        controller.seedRenderableForTesting(text: unclosedText, config: streamingConfig)
        let resolution = controller.resolution(
            for: unclosedText,
            config: streamingConfig.withShouldAnimateText(value: false),
            cacheIdentity: nil
        )
        return (resolution.hasAnyRenderable, resolution.suppressesInitialFade)
    }

    static func coldCompletionIdentityResolution() -> (
        hasRenderable: Bool,
        suppressesInitialFade: Bool
    ) {
        ChatStableStreamingMarkdownController.resetRenderableCacheForTesting()
        let streamingConfig = SwiftStreamingMarkdown.MarkdownRenderConfig.default
            .withShouldAnimateText(value: true)
        let cacheIdentity = "message:text-0"
        let firstController = ChatStableStreamingMarkdownController()
        firstController.seedRenderableForTesting(
            text: "completed text",
            config: streamingConfig,
            cacheIdentity: cacheIdentity
        )

        let completedController = ChatStableStreamingMarkdownController()
        let resolution = completedController.resolution(
            for: "completed text",
            config: streamingConfig.withShouldAnimateText(value: false),
            cacheIdentity: cacheIdentity
        )
        return (resolution.hasAnyRenderable, resolution.suppressesInitialFade)
    }

    static func hasInstanceRenderableAfterVisualConfigChange() -> Bool {
        ChatStableStreamingMarkdownController.resetRenderableCacheForTesting()
        let controller = ChatStableStreamingMarkdownController()
        let initialConfig = SwiftStreamingMarkdown.MarkdownRenderConfig.default
            .withShouldAnimateText(value: true)
        let changedConfig = initialConfig.withParagraphLineSpacing(value: 9)
        controller.seedRenderableForTesting(text: "same text", config: initialConfig)
        return controller.renderable(for: "same text", config: changedConfig) != nil
    }

    static func coldReentryIdentityPrefixResolution() -> (
        hasRenderable: Bool,
        suppressesInitialFade: Bool
    ) {
        ChatStableStreamingMarkdownController.resetRenderableCacheForTesting()
        let config = SwiftStreamingMarkdown.MarkdownRenderConfig.default
            .withShouldAnimateText(value: true)
        let cacheIdentity = "message:text-0"
        let firstController = ChatStableStreamingMarkdownController()
        firstController.seedRenderableForTesting(
            text: "already rendered prefix",
            config: config,
            cacheIdentity: cacheIdentity
        )

        let reenteredController = ChatStableStreamingMarkdownController()
        let resolution = reenteredController.resolution(
            for: "already rendered prefix with new delta",
            config: config,
            cacheIdentity: cacheIdentity
        )
        return (resolution.hasAnyRenderable, resolution.suppressesInitialFade)
    }

    /// Drives a streaming sequence of cumulative markdown snapshots directly through
    /// `ChatStableStreamingMarkdownController.parseNow` without artificial polling sleeps
    /// and reports prefix-freezing metrics.
    static func measureIncrementalStreamParsing(
        steps: [String],
        coalesced: Bool
    ) async -> (
        frozenChunkCount: Int,
        totalParsedUTF8Bytes: Int,
        lastTailUTF8Bytes: Int,
        finalTextMatched: Bool
    ) {
        ChatStableStreamingMarkdownController.resetRenderableCacheForTesting()
        let controller = ChatStableStreamingMarkdownController()
        let config = SwiftStreamingMarkdown.MarkdownRenderConfig.default
            .withShouldAnimateText(value: true)
            .withCoalescesAdjacentTextBlocks(value: coalesced)
        for step in steps {
            await controller.parseNowForTesting(text: step, config: config)
        }
        return (
            frozenChunkCount: controller.frozenChunkCountForTesting,
            totalParsedUTF8Bytes: controller.totalParsedUTF8BytesForTesting,
            lastTailUTF8Bytes: controller.lastParsedTailUTF8BytesForTesting,
            finalTextMatched: controller.renderedTextForTesting == steps.last
        )
    }

    private static func waitUntilRendered(
        _ expectedText: String,
        by controller: ChatStableStreamingMarkdownController
    ) async -> Bool {
        for _ in 0..<200 {
            if controller.renderedTextForTesting == expectedText {
                return true
            }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return false
    }
}
#endif

