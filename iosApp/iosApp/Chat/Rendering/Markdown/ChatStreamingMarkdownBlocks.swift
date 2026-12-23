import SwiftUI
import Combine
import Shared
import SwiftStreamingMarkdown

struct ChatStreamingBlockMarkdownView: View {
    let text: String
    let config: SwiftStreamingMarkdown.MarkdownRenderConfig
    let liveStreaming: Bool
    let renderCacheNamespace: String?
    @Environment(\.chatPacesStreamingTextBlocks) private var pacesTextBlocks
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @StateObject private var controller: ChatStreamingMarkdownBlockController

    init(
        text: String,
        config: SwiftStreamingMarkdown.MarkdownRenderConfig,
        liveStreaming: Bool,
        renderCacheNamespace: String? = nil
    ) {
        self.text = text
        self.config = config
        self.liveStreaming = liveStreaming
        self.renderCacheNamespace = renderCacheNamespace
        _controller = StateObject(wrappedValue: ChatStreamingMarkdownBlockController(
            text: text,
            includeTrailingPartialTableRow: !liveStreaming
        ))
    }

    var body: some View {
        // 结构性隔离:本层每个 delta 都因 `text` 变化重求值,但块列表子树
        // 只依赖 controller 的结构发布。已稳定块继续复用；普通文本尾块把可见
        // 节奏交给内部 Markdown controller，表格尾块仍在本层限频，避免每个
        // table token 都重建整张表。
        let _ = controller.scheduleParse(text: text, includeTrailingPartialTableRow: !liveStreaming)
        ChatStreamingMarkdownBlockListView(
            controller: controller,
            prefixVersion: controller.prefixVersion,
            config: config,
            liveStreaming: liveStreaming,
            renderCacheNamespace: renderCacheNamespace,
            pacesTextBlocks: pacesTextBlocks,
            reduceMotion: reduceMotion
        )
        .equatable()
        .modifier(ChatStreamingRevealProgressModifier(progress: .init(
            hasPendingReveal: liveStreaming || !controller.hasParsed(text))))
        .onAppear {
            controller.scheduleParse(text: text, includeTrailingPartialTableRow: !liveStreaming)
        }
        .onDisappear { controller.cancelParse() }
    }
}

private struct ChatStreamingMarkdownBlockListView: View, @MainActor Equatable {
    let controller: ChatStreamingMarkdownBlockController
    let prefixVersion: UInt64
    let config: SwiftStreamingMarkdown.MarkdownRenderConfig
    let liveStreaming: Bool
    let renderCacheNamespace: String?
    let pacesTextBlocks: Bool
    let reduceMotion: Bool

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.controller === rhs.controller
            && lhs.prefixVersion == rhs.prefixVersion
            && lhs.pacesTextBlocks == rhs.pacesTextBlocks
            && lhs.reduceMotion == rhs.reduceMotion
            && lhs.liveStreaming == rhs.liveStreaming
            && lhs.renderCacheNamespace == rhs.renderCacheNamespace
            && lhs.config == rhs.config
    }

    var body: some View {
        // Keep the split at the mounted prefix. A new tail that settles must not move
        // between ForEach parents and replay its entrance or lose text selection.
        let prefixBlocks = controller.prefixBlocks
        let split = prefixBlocks.count
        #if DEBUG
        let _ = ChatFrozenPrefixPerfProbe.recordListBody(
            blocks: split + controller.tailStore.blocks.count,
            split: split
        )
        #endif
        VStack(alignment: .leading, spacing: config.blockSpacing) {
            if split > 0 {
                ChatFrozenPrefixIsland(
                    blocks: prefixBlocks,
                    prefixVersion: prefixVersion,
                    splitCount: split,
                    config: config.shouldAnimateText ? config.withShouldAnimateText(value: false) : config,
                    pacesTextBlocks: pacesTextBlocks,
                    reduceMotion: reduceMotion,
                    renderCacheNamespace: renderCacheNamespace
                )
                .equatable()
            }
            ChatStreamingMarkdownTailListView(
                tailStore: controller.tailStore,
                controller: controller,
                config: config,
                liveStreaming: liveStreaming,
                pacesTextBlocks: pacesTextBlocks,
                reduceMotion: reduceMotion,
                renderCacheNamespace: renderCacheNamespace
            )
            .equatable()
        }
    }
}

/// Observes only the active tail blocks after `initialPrefixCount`, so tail streaming
/// deltas never re-evaluate `ChatStreamingMarkdownBlockListView` or touch the frozen
/// prefix island.
private struct ChatStreamingMarkdownTailListView: View, @MainActor Equatable {
    @ObservedObject var tailStore: ChatStreamingMarkdownTailStore
    let controller: ChatStreamingMarkdownBlockController
    let config: SwiftStreamingMarkdown.MarkdownRenderConfig
    let liveStreaming: Bool
    let pacesTextBlocks: Bool
    let reduceMotion: Bool
    let renderCacheNamespace: String?

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.tailStore === rhs.tailStore
            && lhs.controller === rhs.controller
            && lhs.liveStreaming == rhs.liveStreaming
            && lhs.pacesTextBlocks == rhs.pacesTextBlocks
            && lhs.reduceMotion == rhs.reduceMotion
            && lhs.renderCacheNamespace == rhs.renderCacheNamespace
            && lhs.config == rhs.config
    }

    var body: some View {
        let tailBlocks = tailStore.blocks
        let lastBlockID = tailBlocks.last?.id
        ForEach(tailBlocks) { block in
            ChatStreamingMarkdownBlockRow(
                block: block,
                config: config,
                isStreamingRow: liveStreaming && block.id == lastBlockID,
                pacesTextBlocks: pacesTextBlocks,
                reduceMotion: reduceMotion,
                initialRevealed: pacesTextBlocks ? controller.initiallyRevealedTextLength(for: block) : 0,
                renderCacheNamespace: renderCacheNamespace
            ).equatable()
        }
    }
}

@MainActor
final class ChatStreamingMarkdownTailStore: ObservableObject {
    @Published var blocks: [ChatStreamingMarkdownBlock]

    init(blocks: [ChatStreamingMarkdownBlock]) {
        self.blocks = blocks
    }
}

/// Hosts settled frozen prefix blocks inside an isolated child `UIHostingController`
/// island so the outer streaming `VStack` and `ScrollView` see all historical tables
/// and prose blocks as a single opaque `UIViewRepresentable` leaf with an O(1) size
/// cache — eliminating AttributeGraph, PreferenceKey, and `placeSubviews` traversal
/// across 30+ historical tables on every tail delta while preserving 100% live UIKit
/// rendering, text selection, link tapping, horizontal table scrolling, and Dynamic Type.
private struct ChatFrozenPrefixIsland: UIViewRepresentable, Equatable {
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.prefixVersion == rhs.prefixVersion
            && lhs.splitCount == rhs.splitCount
            && lhs.pacesTextBlocks == rhs.pacesTextBlocks
            && lhs.reduceMotion == rhs.reduceMotion
            && lhs.renderCacheNamespace == rhs.renderCacheNamespace
            && lhs.config == rhs.config
    }
    struct Signature: Equatable {
        let prefixVersion: UInt64
        let splitCount: Int
        let config: SwiftStreamingMarkdown.MarkdownRenderConfig
        let pacesTextBlocks: Bool
        let reduceMotion: Bool
        let renderCacheNamespace: String?
        let dynamicTypeSize: DynamicTypeSize
        let colorScheme: ColorScheme
        let segmentedBlockEntrance: Bool
        let segmentedEntranceNamespace: String?
        let layoutInvalidationID: String?
        let streamingGraphMessageID: String?
        let bubbleOwnsInitialTextFade: Bool
        let segmentedCardEntranceKey: String?
        let codeCopyHitOutset: CGFloat?
        let artifactPinAction: ChatArtifactPinHandler?
        let artifactMessageID: String?
        let locale: Locale
    }

    let blocks: [ChatStreamingMarkdownBlock]
    let prefixVersion: UInt64
    let splitCount: Int
    let config: SwiftStreamingMarkdown.MarkdownRenderConfig
    let pacesTextBlocks: Bool
    let reduceMotion: Bool
    let renderCacheNamespace: String?

    @Environment(\.openURL) private var openURL
    @Environment(\.swiftStreamingMarkdownCodeCopyHitOutset) private var codeCopyHitOutset
    @Environment(\.chatArtifactPinAction) private var artifactPinAction
    @Environment(\.chatArtifactMessageID) private var artifactMessageID
    @Environment(\.locale) private var locale
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.markdownSegmentedBlockEntrance) private var segmentedBlockEntrance
    @Environment(\.markdownSegmentedBlockEntranceNamespace) private var segmentedEntranceNamespace
    @Environment(\.markdownLayoutInvalidationID) private var layoutInvalidationID
    @Environment(\.chatStreamingGraphMessageID) private var streamingGraphMessageID
    @Environment(\.chatBubbleOwnsInitialTextFade) private var bubbleOwnsInitialTextFade
    @Environment(\.chatSegmentedCardEntranceKey) private var segmentedCardEntranceKey
    @Environment(\.swiftStreamingMarkdownCodeBlockHeaderAccessory) private var codeBlockHeaderAccessory

    private var signature: Signature {
        Signature(
            prefixVersion: prefixVersion,
            splitCount: splitCount,
            config: config,
            pacesTextBlocks: pacesTextBlocks,
            reduceMotion: reduceMotion,
            renderCacheNamespace: renderCacheNamespace,
            dynamicTypeSize: dynamicTypeSize,
            colorScheme: colorScheme,
            segmentedBlockEntrance: segmentedBlockEntrance,
            segmentedEntranceNamespace: segmentedEntranceNamespace,
            layoutInvalidationID: layoutInvalidationID,
            streamingGraphMessageID: streamingGraphMessageID,
            bubbleOwnsInitialTextFade: bubbleOwnsInitialTextFade,
            segmentedCardEntranceKey: segmentedCardEntranceKey,
            codeCopyHitOutset: codeCopyHitOutset,
            artifactPinAction: artifactPinAction,
            artifactMessageID: artifactMessageID,
            locale: locale
        )
    }

    func makeUIView(context: Context) -> ChatFrozenPrefixHostView {
        let hostView = ChatFrozenPrefixHostView()
        hostView.apply(signature: signature, rootView: buildRootView(hostView: hostView))
        return hostView
    }

    func updateUIView(_ uiView: ChatFrozenPrefixHostView, context: Context) {
        guard uiView.needsUpdate(for: signature) else { return }
        uiView.apply(signature: signature, rootView: buildRootView(hostView: uiView))
    }

    func sizeThatFits(
        _ proposal: ProposedViewSize,
        uiView: ChatFrozenPrefixHostView,
        context: Context
    ) -> CGSize? {
        if uiView.needsUpdate(for: signature) {
            uiView.apply(signature: signature, rootView: buildRootView(hostView: uiView))
        }
        guard let width = proposal.width, width > 0, width.isFinite else {
            return uiView.lastMeasuredSize
        }
        return uiView.measuredSize(forWidth: width)
    }

    static func dismantleUIView(_ uiView: ChatFrozenPrefixHostView, coordinator: ()) {
        uiView.tearDown()
    }

    private func buildRootView(hostView: ChatFrozenPrefixHostView) -> AnyView {
        let content = ChatFrozenMarkdownPrefix(
            blocks: blocks,
            prefixVersion: prefixVersion,
            splitCount: splitCount,
            config: config,
            pacesTextBlocks: pacesTextBlocks,
            reduceMotion: reduceMotion,
            renderCacheNamespace: renderCacheNamespace
        )
        .equatable()
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.height
        } action: { [weak hostView] newHeight in
            hostView?.notifyHostedHeightChanged(newHeight)
        }
        .environment(\.openURL, openURL)
        .environment(\.swiftStreamingMarkdownCodeCopyHitOutset, codeCopyHitOutset)
        .environment(\.chatArtifactPinAction, artifactPinAction)
        .environment(\.chatArtifactMessageID, artifactMessageID)
        .environment(\.locale, locale)
        .environment(\.dynamicTypeSize, dynamicTypeSize)
        .environment(\.colorScheme, colorScheme)
        .environment(\.markdownSegmentedBlockEntrance, segmentedBlockEntrance)
        .environment(\.markdownSegmentedBlockEntranceNamespace, segmentedEntranceNamespace)
        .environment(\.markdownLayoutInvalidationID, layoutInvalidationID)
        .environment(\.chatStreamingGraphMessageID, streamingGraphMessageID)
        .environment(\.chatBubbleOwnsInitialTextFade, bubbleOwnsInitialTextFade)
        .environment(\.chatSegmentedCardEntranceKey, segmentedCardEntranceKey)
        .environment(\.swiftStreamingMarkdownCodeBlockHeaderAccessory, codeBlockHeaderAccessory)
        return AnyView(content)
    }
}

@MainActor
private final class ChatFrozenPrefixHostView: UIView {
    private let hostingController: UIHostingController<AnyView>
    private var lastSignature: ChatFrozenPrefixIsland.Signature?
    private var sizeCache: [Int: CGSize] = [:]
    private(set) var lastMeasuredSize: CGSize?
    private var lastNotifiedHeight: CGFloat = 0

    override init(frame: CGRect) {
        let controller = UIHostingController(rootView: AnyView(EmptyView()))
        controller.view.backgroundColor = .clear
        controller.sizingOptions = [.intrinsicContentSize]
        if #available(iOS 16.4, *) {
            controller.safeAreaRegions = []
        }
        self.hostingController = controller
        super.init(frame: frame)
        backgroundColor = .clear
        addSubview(controller.view)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func needsUpdate(for signature: ChatFrozenPrefixIsland.Signature) -> Bool {
        lastSignature != signature
    }

    func apply(signature: ChatFrozenPrefixIsland.Signature, rootView: AnyView) {
        lastSignature = signature
        sizeCache.removeAll(keepingCapacity: true)
        hostingController.rootView = rootView
        hostingController.view.setNeedsLayout()
    }

    func notifyHostedHeightChanged(_ newHeight: CGFloat) {
        guard newHeight.isFinite, newHeight > 0 else { return }
        guard abs(newHeight - lastNotifiedHeight) > 0.5 else { return }
        lastNotifiedHeight = newHeight
        sizeCache.removeAll(keepingCapacity: true)
        invalidateIntrinsicContentSize()
    }

    func measuredSize(forWidth width: CGFloat) -> CGSize {
        let key = Int((width * 10).rounded())
        if let cached = sizeCache[key] {
            #if DEBUG
            ChatFrozenPrefixPerfProbe.sizeCacheHits += 1
            #endif
            return cached
        }
        #if DEBUG
        ChatFrozenPrefixPerfProbe.sizeCacheMisses += 1
        #endif
        let fitted = hostingController.sizeThatFits(in: CGSize(width: width, height: .greatestFiniteMagnitude))
        let size = CGSize(width: width, height: max(0, fitted.height.rounded(.up)))
        if sizeCache.count >= 8 { sizeCache.removeAll(keepingCapacity: true) }
        sizeCache[key] = size
        lastMeasuredSize = size
        return size
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if hostingController.view.frame != bounds {
            hostingController.view.frame = bounds
        }
    }

    func tearDown() {
        lastSignature = nil
        sizeCache.removeAll(keepingCapacity: false)
        hostingController.rootView = AnyView(EmptyView())
    }
}

private struct ChatFrozenMarkdownPrefix: View, Equatable {
    let blocks: [ChatStreamingMarkdownBlock]
    let prefixVersion: UInt64
    let splitCount: Int
    let config: SwiftStreamingMarkdown.MarkdownRenderConfig
    let pacesTextBlocks: Bool
    let reduceMotion: Bool
    let renderCacheNamespace: String?

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.prefixVersion == rhs.prefixVersion
            && lhs.splitCount == rhs.splitCount
            && lhs.pacesTextBlocks == rhs.pacesTextBlocks
            && lhs.reduceMotion == rhs.reduceMotion
            && lhs.renderCacheNamespace == rhs.renderCacheNamespace
            && lhs.config == rhs.config
    }

    var body: some View {
        #if DEBUG
        let _ = { ChatFrozenPrefixPerfProbe.prefixBodyCount += 1 }()
        #endif
        VStack(alignment: .leading, spacing: config.blockSpacing) {
            ForEach(blocks) { block in
                ChatStreamingMarkdownBlockRow(
                    block: block, config: config, isStreamingRow: false, pacesTextBlocks: pacesTextBlocks,
                    reduceMotion: reduceMotion, initialRevealed: block.textLength,
                    renderCacheNamespace: renderCacheNamespace
                ).equatable()
            }
        }
    }
}

// Keep the same ForEach identity as the tail settles. Compare the complete render configuration
// (including selection, links and animation), without observing the list controller in each row.
private struct ChatStreamingMarkdownBlockRow: View, Equatable {
    let block: ChatStreamingMarkdownBlock
    let config: SwiftStreamingMarkdown.MarkdownRenderConfig
    let isStreamingRow: Bool
    let pacesTextBlocks: Bool
    let reduceMotion: Bool
    let initialRevealed: Int
    let renderCacheNamespace: String?

    var body: some View {
        switch block.kind {
        case .text(let content):
            if pacesTextBlocks {
                ChatStreamingRevealPacer(
                    text: content,
                    isStreaming: isStreamingRow,
                    reduceMotion: reduceMotion,
                    initiallyRevealedUTF16Count: initialRevealed,
                    pacePendingText: initialRevealed < content.utf16.count
                ) { revealedText, isPacingReveal in
                    textBlock(revealedText, id: block.id, isPacingReveal: isPacingReveal)
                }
            } else {
                textBlock(content, id: block.id, isPacingReveal: false)
            }
        case .table(let table):
            // 用 vendor 的真实 Markdown 表格渲染，保留 inline 样式、链接与
            // shouldAnimateText 淡入；块解析只负责隐藏尚未闭合的尾行。
            ChatStableStreamingMarkdownView(
                text: table.markdown,
                config: config,
                cacheIdentity: renderCacheNamespace.map { "\($0):\(block.id)" },
                preservesRenderedTable: true
            )
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func textBlock(_ text: String, id: String, isPacingReveal: Bool) -> some View {
        let effectiveConfig = (!config.shouldAnimateText && isPacingReveal && !reduceMotion)
            ? config.withShouldAnimateText(value: true).withAnimatesAppendedTailAsUnit(value: true)
            : config
        return ChatStableStreamingMarkdownView(
            text: text,
            config: effectiveConfig,
            cacheIdentity: renderCacheNamespace.map { "\($0):\(id)" }
        )
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

@MainActor
final class ChatStreamingMarkdownBlockController: ObservableObject {
    private(set) var blocks: [ChatStreamingMarkdownBlock]
    @Published private(set) var prefixBlocks: [ChatStreamingMarkdownBlock]
    let tailStore: ChatStreamingMarkdownTailStore
    private(set) var parsedText: String
    private(set) var prefixVersion: UInt64 = 0

    let initialPrefixCount: Int
    private var scheduledText: String?
    private var scheduledFinal: Bool
    private var parseGeneration: UInt64 = 0
    private var settledAtInitBlockIDs: Set<String>
    private var tableDetector: ChatStreamingTableDetectionState
    private var incrementalParseState = ChatStreamingMarkdownIncrementalParseState()
    private var frozenPrefixBlocks: [ChatStreamingMarkdownBlock] = []
    private var frozenTailBlockID: String?
    private var frozenTailStartUTF8Offset: Int = 0
    private var frozenPrefixSource: String?
    private var tailTableDetector = ChatStreamingTableDetectionState()
    private var pendingParse: (text: String, includeTrailingPartialTableRow: Bool)?
    private var parseTask: Task<Void, Never>?
    private var lastPublishAt = Date.distantPast

    init(text: String, includeTrailingPartialTableRow: Bool) {
        let detector = ChatStreamingTableDetectionState(text: text)
        var initialIncrementalState = ChatStreamingMarkdownIncrementalParseState()
        let initialBlocks = ChatPerfTrace.measure("MarkdownBlockSplitInitial", count: { text.utf16.count }) {
            if !detector.containsTable, !detector.containsCarriageReturn {
                return detector.hasNonWhitespace
                    ? [ChatStreamingMarkdownBlock(id: "text-0", kind: .text(text))]
                    : []
            }
            let output = ChatStreamingMarkdownBlockParser.parseIncremental(
                in: text,
                includeTrailingPartialTableRow: includeTrailingPartialTableRow,
                state: initialIncrementalState
            )
            initialIncrementalState = output.nextState
            return output.blocks
        }
        let split = max(0, initialBlocks.count - 1)
        blocks = initialBlocks
        prefixBlocks = Array(initialBlocks.prefix(split))
        tailStore = ChatStreamingMarkdownTailStore(blocks: Array(initialBlocks.dropFirst(split)))
        parsedText = text
        scheduledText = text
        scheduledFinal = includeTrailingPartialTableRow
        initialPrefixCount = split
        tableDetector = detector
        incrementalParseState = initialIncrementalState
        if initialBlocks.count > 1 {
            settledAtInitBlockIDs = Set(initialBlocks.dropLast().map(\.id))
        } else {
            settledAtInitBlockIDs = []
        }
        captureFrozenPrefixBoundary(blocks: initialBlocks, source: text)
    }

    func initiallyRevealedTextLength(for block: ChatStreamingMarkdownBlock) -> Int {
        guard case .text(let content) = block.kind else { return 0 }
        // 挂载时已处于后续块之前的非尾块（如流式中途重挂载/LOD 解冻的历史章节），
        // 以及首个表格出现前已由外层 pacer 推进过的介绍正文，均不再从 0 重播。
        if settledAtInitBlockIDs.contains(block.id) {
            return content.utf16.count
        }
        if let index = blocks.firstIndex(where: { $0.id == block.id }),
           !blocks[..<index].contains(where: { preceding in
               if case .table = preceding.kind { return true }
               return false
           }) {
            return content.utf16.count
        }
        return 0
    }

    deinit {
        parseTask?.cancel()
    }

    /// 普通文本尾块不在这里重复限频:块控制器只负责结构拆分，实际 Markdown
    /// 解析已有 single-flight/latest-wins 背压。表格尾块仍保留低频发布，避免
    /// 每个表格 token 都让整张表进入布局；半截行由 block parser 隐藏。
    private func publishInterval(for text: String) -> TimeInterval {
        var isTableTail = false
        if let tail = blocks.last, case .table = tail.kind {
            isTableTail = true
        }
        return Self.publishInterval(utf16Length: text.utf16.count, isTableTail: isTableTail)
    }

    /// 表格尾块发布间隔：连续于表长（无分档）——小表贴近 0.09s，大表渐近
    /// 0.22s（0.09 + 0.13 × (1 − e^(−L/4000))）。锚点值与旧四档
    /// （0.09/0.12/0.16/0.22 @ 0/1.2k/4k/12k）偏差 <12ms，行为等价但无档位边界。
    static func publishInterval(utf16Length length: Int, isTableTail: Bool) -> TimeInterval {
        guard isTableTail else { return 0 }
        return 0.09 + 0.13 * (1 - exp(-Double(length) / 4_000))
    }

    private static func sameSource(_ previous: String, _ next: String) -> Bool {
        previous.utf16.count == next.utf16.count && previous.utf8.count == next.utf8.count
            && ChatStreamingSourcePrefix.matches(previous, in: next, count: previous.utf8.count)
    }

    func hasParsed(_ text: String) -> Bool {
        Self.sameSource(parsedText, text)
    }

    func cancelParse() {
        parseGeneration &+= 1
        parseTask?.cancel()
        parseTask = nil
        pendingParse = nil
        scheduledText = nil
    }

    func scheduleParse(text: String, includeTrailingPartialTableRow: Bool) {
        if let scheduledText, scheduledFinal == includeTrailingPartialTableRow,
           Self.sameSource(scheduledText, text) { return }
        scheduledText = text
        scheduledFinal = includeTrailingPartialTableRow
        pendingParse = (text, includeTrailingPartialTableRow)
        guard parseTask == nil else { return }
        let generation = parseGeneration
        parseTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { if generation == parseGeneration { parseTask = nil } }
            while !Task.isCancelled, let next = pendingParse {
                pendingParse = nil

                let elapsed = Date().timeIntervalSince(lastPublishAt)
                let interval = publishInterval(for: next.text)
                if elapsed < interval {
                    do {
                        try await Task.sleep(nanoseconds: UInt64((interval - elapsed) * 1_000_000_000))
                    } catch {
                        return
                    }
                    guard !Task.isCancelled else { return }
                }
                // 节流窗内若有更新的累计文本到达,直接解析最新值。
                let target = pendingParse ?? next
                pendingParse = nil

                tableDetector.update(with: target.text)
                if !tableDetector.containsTable, !tableDetector.containsCarriageReturn {
                    let parsed: [ChatStreamingMarkdownBlock] = tableDetector.hasNonWhitespace
                        ? [ChatStreamingMarkdownBlock(id: "text-0", kind: .text(target.text))]
                        : []
                    lastPublishAt = Date()
                    publishPreservingSettledBlocks(parsed, text: target.text,
                        isFinal: target.includeTrailingPartialTableRow)
                    continue
                }

                // O(Δ) fast path when all preceding tables are frozen and only the
                // trailing prose block after the last table is growing.
                if let incremental = tryIncrementalTrailingTextUpdate(for: target.text) {
                    lastPublishAt = Date()
                    publishPreservingSettledBlocks(
                        incremental,
                        text: target.text,
                        isFinal: target.includeTrailingPartialTableRow,
                        knownUnchangedPrefixCount: frozenPrefixBlocks.count
                    )
                    continue
                }

                let stateSnapshot = incrementalParseState
                let output = await Task.detached(priority: .userInitiated) {
                    ChatPerfTrace.measure("MarkdownBlockSplit", count: { target.text.utf16.count }) {
                        ChatStreamingMarkdownBlockParser.parseIncremental(
                            in: target.text,
                            includeTrailingPartialTableRow: target.includeTrailingPartialTableRow,
                            state: stateSnapshot
                        )
                    }
                }.value
                guard !Task.isCancelled else { return }
                let parsed = output.blocks
                incrementalParseState = output.nextState
                // 解析串行消费累计全文，当前结果一定晚于上次已发布结果。即使
                // 解析期间又来了 delta，也先发布这次前缀再继续消费最新 pending；
                // 否则长内容解析慢于 chunk 间隔时会永久没有任何结果能发布。
                lastPublishAt = Date()
                publishPreservingSettledBlocks(parsed, text: target.text,
                    isFinal: target.includeTrailingPartialTableRow,
                    knownUnchangedPrefixCount: output.preservedPrefixCount)
                captureFrozenPrefixBoundary(blocks: blocks, source: target.text)
            }
        }
    }

    private func captureFrozenPrefixBoundary(blocks: [ChatStreamingMarkdownBlock], source: String) {
        guard blocks.count >= 2,
              let last = blocks.last,
              case .text(let tailContent) = last.kind,
              !source.utf8.contains(0x0D) else {
            resetFrozenPrefixBoundary()
            return
        }
        let sourceUTF8Count = source.utf8.count
        let tailUTF8Count = tailContent.utf8.count
        let startOffset = sourceUTF8Count - tailUTF8Count
        guard startOffset > 0 else {
            resetFrozenPrefixBoundary()
            return
        }
        let utf8 = source.utf8
        let boundaryIndex = utf8.index(utf8.startIndex, offsetBy: startOffset)
        let prevByte = utf8[utf8.index(before: boundaryIndex)]
        guard prevByte == 0x0A, String(source[boundaryIndex...]) == tailContent else {
            resetFrozenPrefixBoundary()
            return
        }
        frozenPrefixBlocks = Array(blocks.dropLast())
        frozenTailBlockID = last.id
        frozenTailStartUTF8Offset = startOffset
        frozenPrefixSource = source
        tailTableDetector = ChatStreamingTableDetectionState(text: tailContent)
    }

    private func resetFrozenPrefixBoundary() {
        frozenPrefixBlocks.removeAll(keepingCapacity: true)
        frozenTailBlockID = nil
        frozenTailStartUTF8Offset = 0
        frozenPrefixSource = nil
        tailTableDetector = ChatStreamingTableDetectionState()
    }

    private func tryIncrementalTrailingTextUpdate(for text: String) -> [ChatStreamingMarkdownBlock]? {
        guard let tailBlockID = frozenTailBlockID,
              let frozenPrefixSource else {
            return nil
        }
        guard ChatStreamingSourcePrefix.matches(frozenPrefixSource, in: text, count: frozenTailStartUTF8Offset) else {
            resetFrozenPrefixBoundary()
            return nil
        }
        let utf8 = text.utf8
        let boundaryIndex = utf8.index(utf8.startIndex, offsetBy: frozenTailStartUTF8Offset)
        let tailSlice = text[boundaryIndex...]
        guard !tailSlice.utf8.contains(0x0D) else { return nil }
        let tailText = String(tailSlice)
        tailTableDetector.update(with: tailText)
        guard !tailTableDetector.containsTable else { return nil }
        var updated = frozenPrefixBlocks
        if tailTableDetector.hasNonWhitespace {
            updated.append(ChatStreamingMarkdownBlock(id: tailBlockID, kind: .text(tailText)))
        }
        return updated
    }

    /// 前缀块冻结的核心:新解析结果与上一次逐块比较,内容未变的块**复用旧实例**
    /// (包括其中的 String 存储)。这样 ForEach 里已定块的子视图输入按位与上一帧
    /// 完全一致,SwiftUI 直接短路整棵子树;真正重新求值/布局的只有变化中的尾部块。
    /// 全部相等时不发布,避免无效的 objectWillChange。
    private func publishPreservingSettledBlocks(
        _ parsed: [ChatStreamingMarkdownBlock],
        text: String,
        isFinal: Bool,
        knownUnchangedPrefixCount: Int = 0
    ) {
        var merged = parsed
        var changed = merged.count != blocks.count
        var frozenPrefixMutated = false
        let skipLimit = min(knownUnchangedPrefixCount, min(merged.count, blocks.count))
        for index in 0..<skipLimit {
            merged[index] = blocks[index]
        }
        for index in skipLimit..<merged.count {
            if index < blocks.count, blocks[index] == merged[index] {
                merged[index] = blocks[index]
            } else {
                changed = true
                if index < initialPrefixCount {
                    frozenPrefixMutated = true
                }
            }
        }
        if merged.count < initialPrefixCount {
            frozenPrefixMutated = true
        }
        // Partial rows that do not change the visible blocks stay silent. Only the
        // final snapshot needs a parse acknowledgement when its blocks are unchanged.
        guard changed || (isFinal && parsedText != text) else { return }
        parsedText = text
        if changed {
            blocks = merged
            let split = min(initialPrefixCount, max(0, merged.count - 1))
            if frozenPrefixMutated || split != prefixBlocks.count {
                prefixVersion &+= 1
                prefixBlocks = Array(merged.prefix(split))
            }
            tailStore.blocks = Array(merged.dropFirst(split))
            if isFinal {
                objectWillChange.send()
            }
        } else {
            objectWillChange.send()
        }
    }
}

struct ChatStreamingMarkdownBlock: Identifiable, Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case text(String)
        case table(ChatStreamingMarkdownTable)
    }

    let id: String
    let kind: Kind
    var textLength: Int {
        if case .text(let content) = kind { return content.utf16.count }
        return 0
    }
}

struct ChatStreamingMarkdownTable: Equatable, Sendable {
    let id: String
    let markdown: String
    let headers: [String]
    let rows: [[String]]
}

struct ChatStreamingMarkdownParsedTable: Sendable {
    let table: ChatStreamingMarkdownTable
    let consumedLineCount: Int
}

#if DEBUG
enum ChatFrozenPrefixPerfProbe {
    nonisolated(unsafe) static var listBodyCount = 0
    nonisolated(unsafe) static var lastBlocksCount = 0
    nonisolated(unsafe) static var lastSplit = 0
    nonisolated(unsafe) static var sizeCacheHits = 0
    nonisolated(unsafe) static var sizeCacheMisses = 0
    nonisolated(unsafe) static var sizeCacheBypassed = 0
    nonisolated(unsafe) static var prefixBodyCount = 0

    static func reset() {
        listBodyCount = 0
        lastBlocksCount = 0
        lastSplit = 0
        sizeCacheHits = 0
        sizeCacheMisses = 0
        sizeCacheBypassed = 0
        prefixBodyCount = 0
    }

    static func recordListBody(blocks: Int, split: Int) {
        listBodyCount += 1
        lastBlocksCount = blocks
        lastSplit = split
    }
}
#endif
