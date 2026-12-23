import SwiftUI
import UIKit
import Observation
import SwiftStreamingMarkdown

/// Imperative UIKit container that hosts streaming Markdown blocks (frozen prefix chunks,
/// active tail chunk, and table blocks) directly in UIKit child `UIHostingController` slots.
///
/// Key performance properties:
/// 1. Streaming deltas pushed through `ChatStreamingImperativeMarkdownChannel` update only
///    the active tail chunk's `@Observable` box without mutating `@State` in
///    `ChatStreamingRevealPacer` or re-evaluating `ChatAssistantMarkdownView` /
///    `ChatMarkdownMediaContent` / `ChatStreamingBlockMarkdownView`.
/// 2. Frozen prefix chunks and preceding blocks retain their exact `UIHostingController`
///    and cached height by width — zero SwiftUI diff and zero re-measurement while the
///    active tail grows.
/// 3. Table blocks render via standard `SwiftStreamingMarkdown.DocumentView` -> `TableView`
///    (seamlessly adopting Track A's UIKit `MarkdownTableUIView`), while trailing `.text`
///    blocks after a frozen table keep pacing and `ChatStreamingTailCoordinator` direct-append
///    active.
/// 4. Completion transitions (`liveStreaming: true -> false`) reuse all existing `ChunkSlot`
///    instances in place, preserving `ParagraphUIView` and `TableView` identities with zero
///    flicker or relayout jump.
struct NativeStreamingMarkdownContainerView: View {
    let text: String
    let config: SwiftStreamingMarkdown.MarkdownRenderConfig
    let liveStreaming: Bool
    let renderCacheNamespace: String?

    @Environment(\.openURL) private var openURL
    @Environment(\.locale) private var locale
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.chatPacesStreamingTextBlocks) private var pacesTextBlocks
    @Environment(\.chatStreamingTailCoordinator) private var tailCoordinator
    @Environment(\.chatStreamingImperativeChannel) private var imperativeChannel
    @Environment(\.chatBubbleOwnsInitialTextFade) private var bubbleOwnsInitialTextFade
    @Environment(\.chatSegmentedCardEntranceKey) private var segmentedCardEntranceKey
    @Environment(\.markdownSegmentedBlockEntrance) private var segmentedBlockEntrance
    @Environment(\.markdownLayoutInvalidationID) private var layoutInvalidationID
    @Environment(\.chatStreamingGraphMessageID) private var streamingGraphMessageID
    @Environment(\.swiftStreamingMarkdownCodeCopyHitOutset) private var codeCopyHitOutset
    @Environment(\.swiftStreamingMarkdownCodeBlockHeaderAccessory) private var codeBlockHeaderAccessory
    @Environment(\.chatArtifactPinAction) private var artifactPinAction
    @Environment(\.chatArtifactMessageID) private var artifactMessageID

    @State private var hasPendingReveal = false

    var body: some View {
        let envSnapshot = NativeStreamingChunkEnvironment(
            openURL: openURL,
            locale: locale,
            colorScheme: colorScheme,
            dynamicTypeSize: dynamicTypeSize,
            reduceMotion: reduceMotion,
            layoutInvalidationID: layoutInvalidationID,
            codeCopyHitOutset: codeCopyHitOutset,
            codeBlockHeaderAccessory: codeBlockHeaderAccessory,
            artifactPinAction: artifactPinAction,
            artifactMessageID: artifactMessageID
        )
        NativeStreamingMarkdownRepresentable(
            text: text,
            config: config,
            liveStreaming: liveStreaming,
            renderCacheNamespace: renderCacheNamespace,
            pacesTextBlocks: pacesTextBlocks,
            tailCoordinator: tailCoordinator,
            imperativeChannel: imperativeChannel,
            bubbleOwnsInitialTextFade: bubbleOwnsInitialTextFade,
            segmentedCardEntranceKey: segmentedCardEntranceKey,
            segmentedBlockEntrance: segmentedBlockEntrance,
            streamingGraphMessageID: streamingGraphMessageID,
            environmentSnapshot: envSnapshot,
            onPendingRevealChanged: { pending in
                if hasPendingReveal != pending {
                    hasPendingReveal = pending
                }
            }
        )
        .modifier(ChatStreamingRevealProgressModifier(progress: .init(
            hasPendingReveal: hasPendingReveal
        )))
    }
}

private struct NativeStreamingChunkEnvironment {
    let openURL: OpenURLAction
    let locale: Locale
    let colorScheme: ColorScheme
    let dynamicTypeSize: DynamicTypeSize
    let reduceMotion: Bool
    let layoutInvalidationID: String?
    let codeCopyHitOutset: CGFloat?
    let codeBlockHeaderAccessory: ((_ code: String, _ language: String?) -> AnyView?)?
    let artifactPinAction: ChatArtifactPinHandler?
    let artifactMessageID: String?

    func matchesStructuralEnvironment(_ other: Self) -> Bool {
        locale == other.locale
            && colorScheme == other.colorScheme
            && dynamicTypeSize == other.dynamicTypeSize
            && reduceMotion == other.reduceMotion
            && layoutInvalidationID == other.layoutInvalidationID
            && codeCopyHitOutset == other.codeCopyHitOutset
            && (codeBlockHeaderAccessory != nil) == (other.codeBlockHeaderAccessory != nil)
            && artifactPinAction === other.artifactPinAction
            && artifactMessageID == other.artifactMessageID
    }
}

private struct NativeStreamingMarkdownRepresentable: UIViewRepresentable {
    let text: String
    let config: SwiftStreamingMarkdown.MarkdownRenderConfig
    let liveStreaming: Bool
    let renderCacheNamespace: String?
    let pacesTextBlocks: Bool
    let tailCoordinator: ChatStreamingTailCoordinator?
    let imperativeChannel: ChatStreamingImperativeMarkdownChannel?
    let bubbleOwnsInitialTextFade: Bool
    let segmentedCardEntranceKey: String?
    let segmentedBlockEntrance: Bool
    let streamingGraphMessageID: String?
    let environmentSnapshot: NativeStreamingChunkEnvironment
    let onPendingRevealChanged: (Bool) -> Void

    func makeCoordinator() -> NativeStreamingMarkdownHostController {
        NativeStreamingMarkdownHostController()
    }

    func makeUIView(context: Context) -> NativeStreamingMarkdownHostUIView {
        let hostView = NativeStreamingMarkdownHostUIView()
        context.coordinator.attach(hostView: hostView)
        context.coordinator.applySwiftUIUpdate(
            text: text,
            config: config,
            liveStreaming: liveStreaming,
            renderCacheNamespace: renderCacheNamespace,
            pacesTextBlocks: pacesTextBlocks,
            tailCoordinator: tailCoordinator,
            imperativeChannel: imperativeChannel,
            bubbleOwnsInitialTextFade: bubbleOwnsInitialTextFade,
            segmentedCardEntranceKey: segmentedCardEntranceKey,
            segmentedBlockEntrance: segmentedBlockEntrance,
            streamingGraphMessageID: streamingGraphMessageID,
            environmentSnapshot: environmentSnapshot,
            onPendingRevealChanged: onPendingRevealChanged
        )
        return hostView
    }

    func updateUIView(_ uiView: NativeStreamingMarkdownHostUIView, context: Context) {
        context.coordinator.applySwiftUIUpdate(
            text: text,
            config: config,
            liveStreaming: liveStreaming,
            renderCacheNamespace: renderCacheNamespace,
            pacesTextBlocks: pacesTextBlocks,
            tailCoordinator: tailCoordinator,
            imperativeChannel: imperativeChannel,
            bubbleOwnsInitialTextFade: bubbleOwnsInitialTextFade,
            segmentedCardEntranceKey: segmentedCardEntranceKey,
            segmentedBlockEntrance: segmentedBlockEntrance,
            streamingGraphMessageID: streamingGraphMessageID,
            environmentSnapshot: environmentSnapshot,
            onPendingRevealChanged: onPendingRevealChanged
        )
    }

    static func dismantleUIView(
        _ uiView: NativeStreamingMarkdownHostUIView,
        coordinator: NativeStreamingMarkdownHostController
    ) {
        coordinator.teardown()
    }

    func sizeThatFits(
        _ proposal: ProposedViewSize,
        uiView: NativeStreamingMarkdownHostUIView,
        context: Context
    ) -> CGSize? {
        guard let width = proposal.width, width > 0, width.isFinite else { return nil }
        return context.coordinator.measureSize(forWidth: width)
    }
}

// MARK: - Observable Chunk Slot Host (Zero host.rootView Replacement)

@MainActor
@Observable
private final class NativeStreamingChunkBox {
    var renderable: SwiftStreamingMarkdown.RenderableDocument
    var config: SwiftStreamingMarkdown.MarkdownRenderConfig
    var animateInitialText: Bool
    var usesLayerBackedTableAnimation: Bool
    var animatesSegmentedBlocks: Bool
    var segmentedEntranceNamespace: String?
    var tailSink: SwiftStreamingMarkdown.MarkdownStreamingTailSink?
    var env: NativeStreamingChunkEnvironment

    init(
        renderable: SwiftStreamingMarkdown.RenderableDocument,
        config: SwiftStreamingMarkdown.MarkdownRenderConfig,
        animateInitialText: Bool,
        usesLayerBackedTableAnimation: Bool,
        animatesSegmentedBlocks: Bool,
        segmentedEntranceNamespace: String?,
        tailSink: SwiftStreamingMarkdown.MarkdownStreamingTailSink?,
        env: NativeStreamingChunkEnvironment
    ) {
        self.renderable = renderable
        self.config = config
        self.animateInitialText = animateInitialText
        self.usesLayerBackedTableAnimation = usesLayerBackedTableAnimation
        self.animatesSegmentedBlocks = animatesSegmentedBlocks
        self.segmentedEntranceNamespace = segmentedEntranceNamespace
        self.tailSink = tailSink
        self.env = env
    }
}

private struct NativeStreamingChunkRootView: View {
    let box: NativeStreamingChunkBox
    let onHeightChanged: (CGFloat) -> Void

    var body: some View {
        SwiftStreamingMarkdown.DocumentView(
            renderableDocument: box.renderable,
            config: box.config,
            animateInitialText: box.animateInitialText,
            usesLayerBackedTableAnimation: box.usesLayerBackedTableAnimation,
            usesTextKit1ForAttachmentFreeText: true
        )
        .environment(\.openURL, box.env.openURL)
        .environment(\.locale, box.env.locale)
        .environment(\.colorScheme, box.env.colorScheme)
        .environment(\.dynamicTypeSize, box.env.dynamicTypeSize)
        .environment(\.markdownLayoutInvalidationID, box.env.layoutInvalidationID)
        .environment(\.swiftStreamingMarkdownCodeCopyHitOutset, box.env.codeCopyHitOutset)
        .environment(\.swiftStreamingMarkdownCodeBlockHeaderAccessory, box.env.codeBlockHeaderAccessory)
        .environment(\.chatArtifactPinAction, box.env.artifactPinAction)
        .environment(\.chatArtifactMessageID, box.env.artifactMessageID)
        .environment(\.markdownSegmentedBlockEntrance, box.animatesSegmentedBlocks)
        .environment(\.markdownSegmentedBlockEntranceNamespace, box.segmentedEntranceNamespace)
        .environment(\.markdownStreamingTailSink, box.tailSink)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.height
        } action: { height in
            onHeightChanged(height)
        }
    }
}

private struct NativeStreamingSlotKey: Hashable {
    let blockID: String
    let chunkID: String
}

@MainActor
private final class NativeStreamingChunkSlot {
    let key: NativeStreamingSlotKey
    let box: NativeStreamingChunkBox
    let host: UIHostingController<NativeStreamingChunkRootView>
    var measuredWidth: CGFloat = 0
    var cachedHeight: CGFloat = 0
    var liveObservedHeight: CGFloat?
    var isHeightDirty = true
    var pendingFlushHeightInvalidation = false
    var isFrozen = false
    var lastRenderGeneration: UInt64 = 0
    var lastPlaceholderUTF16Count: Int = 0
    var lastVisualConfigHash: Int = 0

    init(
        key: NativeStreamingSlotKey,
        box: NativeStreamingChunkBox,
        initialWidth: CGFloat = 0,
        onHeightChanged: @escaping (CGFloat) -> Void
    ) {
        self.key = key
        self.box = box
        let controller = UIHostingController(rootView: NativeStreamingChunkRootView(
            box: box,
            onHeightChanged: onHeightChanged
        ))
        controller.safeAreaRegions = []
        controller.view.backgroundColor = .clear
        controller.view.translatesAutoresizingMaskIntoConstraints = true
        if initialWidth > 0, initialWidth.isFinite {
            controller.view.frame = CGRect(x: 0, y: 0, width: initialWidth, height: 1)
        }
        self.host = controller
    }

    func applyObservedHeight(_ height: CGFloat, containerWidth: CGFloat) -> Bool {
        guard height.isFinite, height >= 0 else { return false }
        let resolved = height.rounded(.up)
        let previous = liveObservedHeight ?? cachedHeight
        liveObservedHeight = resolved
        cachedHeight = resolved
        if containerWidth > 0, containerWidth.isFinite {
            measuredWidth = containerWidth
        } else if host.view.bounds.width > 0 {
            measuredWidth = host.view.bounds.width
        }
        isHeightDirty = false
        pendingFlushHeightInvalidation = false
        return abs(resolved - previous) > 0.5
    }

    func measureHeight(forWidth width: CGFloat) -> CGFloat {
        guard width > 0, width.isFinite else { return liveObservedHeight ?? cachedHeight }
        if !isHeightDirty && !pendingFlushHeightInvalidation && abs(measuredWidth - width) <= 0.5 {
            return liveObservedHeight ?? cachedHeight
        }
        let fitted = host.sizeThatFits(in: CGSize(width: width, height: .greatestFiniteMagnitude))
        let resolvedHeight = fitted.height.isFinite ? max(0, fitted.height.rounded(.up)) : 0
        measuredWidth = width
        liveObservedHeight = nil
        cachedHeight = resolvedHeight
        // When an `@Observable` box update was just applied, SwiftUI has not yet flushed
        // `NativeStreamingChunkRootView.body`; keep `isHeightDirty = true` until
        // `onGeometryChange` reports the true post-flush height.
        if !pendingFlushHeightInvalidation {
            isHeightDirty = false
        }
        return resolvedHeight
    }
}

// MARK: - UIKit Host View

@MainActor
final class NativeStreamingMarkdownHostUIView: UIView {
    weak var controller: NativeStreamingMarkdownHostController?
    private(set) var reportedTotalHeight: CGFloat = 0

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        clipsToBounds = false
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var intrinsicContentSize: CGSize {
        CGSize(width: UIView.noIntrinsicMetric, height: reportedTotalHeight)
    }

    func updateReportedHeight(_ newHeight: CGFloat, invalidateIntrinsic: Bool) {
        let clamped = newHeight.isFinite ? max(0, newHeight) : 0
        let changed = abs(clamped - reportedTotalHeight) > 0.5
        reportedTotalHeight = clamped
        if changed && invalidateIntrinsic {
            setNeedsLayout()
            invalidateIntrinsicContentSize()
        }
    }

    var isOffscreenInEnclosingScrollView: Bool {
        guard window != nil else { return false }
        var cursor = superview
        while let current = cursor {
            if let scrollView = current as? UIScrollView, !(scrollView is UITextView) {
                let rectInScroll = convert(bounds, to: scrollView)
                let visibleTop = scrollView.bounds.minY - 120
                let visibleBottom = scrollView.bounds.maxY + 120
                return rectInScroll.maxY < visibleTop || rectInScroll.minY > visibleBottom
            }
            cursor = current.superview
        }
        return false
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        controller?.layoutSlots(in: bounds)
    }
}

// MARK: - Host Controller (Blocks + Per-Block Markdown Controllers + Table-Aware Pacer)

@MainActor
final class NativeStreamingMarkdownHostController: ChatStreamingImperativeMarkdownTarget {
    private struct BlockState {
        let id: String
        let isTable: Bool
        let markdownController: ChatStableStreamingMarkdownController
        /// For post-table `.text` blocks paced internally by the container.
        var pacedUTF16Count: Int
        var isInternallyPacing: Bool
        var targetContent: String
        var internalTailCoordinator: ChatStreamingTailCoordinator?
        var lastTickUptime: TimeInterval?
        var pacingTask: Task<Void, Never>?
    }

    private weak var hostView: NativeStreamingMarkdownHostUIView?
    private weak var attachedChannel: ChatStreamingImperativeMarkdownChannel?
    private weak var outerTailCoordinator: ChatStreamingTailCoordinator?

    private var currentConfig: SwiftStreamingMarkdown.MarkdownRenderConfig = .default
    private var currentVisualConfigHash: Int = 0
    private var currentLiveStreaming = false
    private var currentRenderCacheNamespace: String?
    private var currentPacesTextBlocks = false
    private var currentImperativeReduceMotion = false
    private var currentBubbleOwnsInitialTextFade = false
    private var currentSegmentedCardEntranceKey: String?
    private var currentSegmentedBlockEntrance = false
    private var currentStreamingGraphMessageID: String?
    private var currentEnv: NativeStreamingChunkEnvironment?
    private var onPendingRevealChanged: ((Bool) -> Void)?

    /// Tracks whether `ChatStreamingRevealPacer` is currently driving text imperatively
    /// (bypassing SwiftUI prop updates).
    private var imperativeModeActive = false
    private var imperativeTableModeActive = false
    private var authoritativeText = ""
    private var lastPublishedBlocksText = ""
    private var lastBlockIncludePartialTableRow = true

    // Incremental block splitting state (matches ChatStreamingMarkdownBlockController).
    private var blocks: [ChatStreamingMarkdownBlock] = []
    private var blockStatesByID: [String: BlockState] = [:]
    private var settledAtInitBlockIDs: Set<String> = []
    private var hasInitializedBlocks = false
    private var incrementalParseState = ChatStreamingMarkdownIncrementalParseState()
    private var tableDetector = ChatStreamingTableDetectionState()
    private var frozenPrefixBlocks: [ChatStreamingMarkdownBlock] = []
    private var frozenTailBlockID: String?
    private var frozenTailStartUTF8Offset = 0
    private var frozenPrefixSource: String?
    private var tailTableDetector = ChatStreamingTableDetectionState()
    private var pendingBlockParse: (text: String, includeTrailingPartialTableRow: Bool)?
    private var blockParseTask: Task<Void, Never>?
    private var blockParseGeneration: UInt64 = 0
    private var lastBlockPublishAt = Date.distantPast
    private var lastScheduledBlockText: String?
    private var lastScheduledBlockFinal = false

    // UIKit child hosting slots keyed by (blockID, chunkID).
    private var orderedSlotKeys: [NativeStreamingSlotKey] = []
    private var slotsByKey: [NativeStreamingSlotKey: NativeStreamingChunkSlot] = [:]
    private var lastMeasuredWidth: CGFloat = 0
    private var lastReportedPendingReveal: Bool?
    private var pendingLayoutDirtyMark = false

    // Coalescing timer for imperative syntax re-parses so rapid 16ms pacer ticks
    // through code fences/lists/bold markers coalesce to ~48ms while plain text stays 60fps.
    private static let imperativeSyntaxCoalesceSeconds: TimeInterval = 0.048
    private var lastImperativeSyntaxPushUptime: TimeInterval = 0
    private var pendingImperativeSyntaxText: String?
    private var pendingImperativeSyntaxWorkItem: DispatchWorkItem?

    var isOffscreenInScrollView: Bool {
        hostView?.isOffscreenInEnclosingScrollView ?? false
    }

    var hasPendingInternalWork: Bool {
        if pendingImperativeSyntaxWorkItem != nil || blockParseTask != nil || pendingBlockParse != nil {
            return true
        }
        for block in blocks {
            guard let state = blockStatesByID[block.id] else { return true }
            if state.isInternallyPacing {
                return true
            }
            let expectedText: String
            switch block.kind {
            case .text(let content):
                expectedText = content
            case .table(let table):
                expectedText = table.markdown
            }
            if !state.markdownController.hasRendered(expectedText) {
                return true
            }
        }
        return false
    }

    var onInternalWorkSettled: (() -> Void)?

    func attach(hostView: NativeStreamingMarkdownHostUIView) {
        self.hostView = hostView
        hostView.controller = self
    }

    func teardown() {
        attachedChannel?.detach(target: self)
        attachedChannel = nil
        pendingImperativeSyntaxWorkItem?.cancel()
        pendingImperativeSyntaxWorkItem = nil
        pendingImperativeSyntaxText = nil
        blockParseGeneration &+= 1
        blockParseTask?.cancel()
        blockParseTask = nil
        pendingBlockParse = nil
        for state in blockStatesByID.values {
            state.pacingTask?.cancel()
            state.markdownController.cancelInFlightParseOnDisappear()
            state.markdownController.onSnapshotPublished = nil
        }
        blockStatesByID.removeAll()
        for slot in slotsByKey.values {
            slot.host.view.removeFromSuperview()
        }
        slotsByKey.removeAll()
        orderedSlotKeys.removeAll()
        onPendingRevealChanged = nil
        onInternalWorkSettled = nil
        hostView?.controller = nil
        hostView = nil
    }

    // MARK: - SwiftUI Update Path

    fileprivate func applySwiftUIUpdate(
        text: String,
        config: SwiftStreamingMarkdown.MarkdownRenderConfig,
        liveStreaming: Bool,
        renderCacheNamespace: String?,
        pacesTextBlocks: Bool,
        tailCoordinator: ChatStreamingTailCoordinator?,
        imperativeChannel: ChatStreamingImperativeMarkdownChannel?,
        bubbleOwnsInitialTextFade: Bool,
        segmentedCardEntranceKey: String?,
        segmentedBlockEntrance: Bool,
        streamingGraphMessageID: String?,
        environmentSnapshot: NativeStreamingChunkEnvironment,
        onPendingRevealChanged: @escaping (Bool) -> Void
    ) {
        self.onPendingRevealChanged = onPendingRevealChanged
        let visualHash = ChatStableStreamingMarkdownController.cachedVisualConfigHash(for: config)
        let visualLayoutChanged = visualHash != currentVisualConfigHash
            || config.blockSpacing != currentConfig.blockSpacing
        let animationOnlyChanged = !visualLayoutChanged && (
            config.shouldAnimateText != currentConfig.shouldAnimateText ||
            config.animatesAppendedTailAsUnit != currentConfig.animatesAppendedTailAsUnit
        )
        let interactionChanged = config.textContextMenu != currentConfig.textContextMenu
            || config.citationConfig != currentConfig.citationConfig
        let envChanged = currentEnv.map { !$0.matchesStructuralEnvironment(environmentSnapshot) } ?? true
        let liveChanged = liveStreaming != currentLiveStreaming
        let namespaceChanged = renderCacheNamespace != currentRenderCacheNamespace
        let pacesChanged = pacesTextBlocks != currentPacesTextBlocks
        let reduceMotionChanged = currentEnv?.reduceMotion != environmentSnapshot.reduceMotion

        currentConfig = config
        currentVisualConfigHash = visualHash
        currentLiveStreaming = liveStreaming
        currentRenderCacheNamespace = renderCacheNamespace
        currentPacesTextBlocks = pacesTextBlocks
        outerTailCoordinator = tailCoordinator
        currentBubbleOwnsInitialTextFade = bubbleOwnsInitialTextFade
        currentSegmentedCardEntranceKey = segmentedCardEntranceKey
        currentSegmentedBlockEntrance = segmentedBlockEntrance
        currentStreamingGraphMessageID = streamingGraphMessageID
        currentEnv = environmentSnapshot

        // Attach/detach imperative channel (only eligible for single-document block path without segmented hold).
        if let imperativeChannel, !segmentedBlockEntrance {
            if attachedChannel !== imperativeChannel {
                attachedChannel?.detach(target: self)
                attachedChannel = imperativeChannel
                imperativeChannel.attach(target: self)
            }
        } else if let attachedChannel {
            attachedChannel.detach(target: self)
            self.attachedChannel = nil
        }

        if envChanged {
            for slot in slotsByKey.values {
                slot.box.env = environmentSnapshot
                slot.isHeightDirty = true
            }
        }

        // When reduceMotion flips on or outer table pacing turns off, reveal full text immediately.
        if (reduceMotionChanged && environmentSnapshot.reduceMotion)
            || (pacesChanged && !pacesTextBlocks && !liveStreaming) {
            imperativeTableModeActive = false
            flushAllInternalPacingImmediately()
        }

        // If the imperative channel already pushed a newer text prefix during live streaming,
        // do not regress to an older SwiftUI prop snapshot on an unrelated outer re-evaluation.
        let effectiveText: String
        if imperativeModeActive && liveStreaming && text.utf16.count < authoritativeText.utf16.count
            && ChatStreamingTailCoordinator.hasUTF16PrefixFast(authoritativeText, matching: text, length: text.utf16.count) {
            effectiveText = authoritativeText
        } else {
            effectiveText = text
            if !liveStreaming {
                imperativeModeActive = false
            }
        }

        let textChanged = effectiveText != authoritativeText
        authoritativeText = effectiveText

        if !hasInitializedBlocks {
            hasInitializedBlocks = true
            initializeBlocksSynchronously(text: effectiveText, includeTrailingPartialTableRow: !liveStreaming)
            reconcileBlockControllersAndSlots(forceReschedule: true, markHeightDirty: true)
            updatePendingRevealState()
            return
        }

        if textChanged || liveChanged {
            scheduleBlockSplit(text: effectiveText, includeTrailingPartialTableRow: !liveStreaming)
        }
        if visualLayoutChanged || animationOnlyChanged || interactionChanged || envChanged ||
            liveChanged || namespaceChanged || pacesChanged {
            let refreshAll = visualLayoutChanged || interactionChanged || namespaceChanged || envChanged
            reconcileBlockControllersAndSlots(
                forceReschedule: refreshAll || liveChanged || animationOnlyChanged || pacesChanged,
                markHeightDirty: visualLayoutChanged || envChanged,
                preservedCount: refreshAll ? 0 : blocks.count
            )
        }
        updatePendingRevealState()
    }

    // MARK: - ChatStreamingImperativeMarkdownTarget

    func applyImperativeStreamingText(
        _ text: String,
        isStreaming: Bool,
        reduceMotion: Bool,
        liveRenderingEnabled: Bool
    ) {
        imperativeModeActive = true
        imperativeTableModeActive = false
        currentImperativeReduceMotion = reduceMotion
        currentLiveStreaming = isStreaming && liveRenderingEnabled
        authoritativeText = text
        let now = ProcessInfo.processInfo.systemUptime
        let elapsed = now - lastImperativeSyntaxPushUptime
        if !currentLiveStreaming || reduceMotion || elapsed >= Self.imperativeSyntaxCoalesceSeconds {
            pendingImperativeSyntaxWorkItem?.cancel()
            pendingImperativeSyntaxWorkItem = nil
            pendingImperativeSyntaxText = nil
            lastImperativeSyntaxPushUptime = now
            scheduleBlockSplit(text: text, includeTrailingPartialTableRow: !currentLiveStreaming)
            updatePendingRevealState()
            return
        }
        pendingImperativeSyntaxText = text
        if pendingImperativeSyntaxWorkItem == nil {
            let remaining = max(0.012, Self.imperativeSyntaxCoalesceSeconds - elapsed)
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.pendingImperativeSyntaxWorkItem = nil
                guard let latest = self.pendingImperativeSyntaxText else { return }
                self.pendingImperativeSyntaxText = nil
                self.lastImperativeSyntaxPushUptime = ProcessInfo.processInfo.systemUptime
                self.scheduleBlockSplit(text: latest, includeTrailingPartialTableRow: !self.currentLiveStreaming)
                self.updatePendingRevealState()
            }
            pendingImperativeSyntaxWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + remaining, execute: work)
        }
    }

    func applyImperativeTableDocument(
        fullText: String,
        isStreaming: Bool,
        reduceMotion: Bool,
        liveRenderingEnabled: Bool
    ) {
        pendingImperativeSyntaxWorkItem?.cancel()
        pendingImperativeSyntaxWorkItem = nil
        pendingImperativeSyntaxText = nil
        imperativeModeActive = true
        imperativeTableModeActive = !reduceMotion
        currentImperativeReduceMotion = reduceMotion
        currentPacesTextBlocks = !reduceMotion
        currentLiveStreaming = isStreaming && liveRenderingEnabled
        authoritativeText = fullText
        if reduceMotion {
            flushAllInternalPacingImmediately()
        }
        scheduleBlockSplit(text: fullText, includeTrailingPartialTableRow: !currentLiveStreaming)
        updatePendingRevealState()
    }

    func handleDirectAppendHeightChanged(revealedUTF16Count: Int) {
        guard let tailKey = orderedSlotKeys.last,
              let tailSlot = slotsByKey[tailKey] else {
            return
        }
        tailSlot.isHeightDirty = true
        tailSlot.pendingFlushHeightInvalidation = true
        tailSlot.host.view.setNeedsLayout()
        remeasureAndNotifyHeightChangeIfNeeded()
    }

    func flushFinalText(_ text: String, reduceMotion: Bool) {
        pendingImperativeSyntaxWorkItem?.cancel()
        pendingImperativeSyntaxWorkItem = nil
        pendingImperativeSyntaxText = nil
        imperativeModeActive = false
        currentImperativeReduceMotion = reduceMotion
        currentLiveStreaming = false
        authoritativeText = text
        if reduceMotion {
            imperativeTableModeActive = false
            flushAllInternalPacingImmediately()
        }
        scheduleBlockSplit(text: text, includeTrailingPartialTableRow: true)
        // Only the open tail and actively pacing blocks need a final parse.
        reconcileBlockControllersAndSlots(forceReschedule: true, markHeightDirty: false,
                                          preservedCount: blocks.count)
        updatePendingRevealState()
    }

    // MARK: - Block Splitting (Matches ChatStreamingMarkdownBlockController)

    private func initializeBlocksSynchronously(text: String, includeTrailingPartialTableRow: Bool) {
        tableDetector = ChatStreamingTableDetectionState(text: text)
        let initialBlocks: [ChatStreamingMarkdownBlock] = ChatPerfTrace.measure(
            "MarkdownBlockSplitInitial",
            count: { text.utf16.count }
        ) {
            if !tableDetector.containsTable, !tableDetector.containsCarriageReturn {
                return tableDetector.hasNonWhitespace
                    ? [ChatStreamingMarkdownBlock(id: "text-0", kind: .text(text))]
                    : []
            }
            let output = ChatStreamingMarkdownBlockParser.parseIncremental(
                in: text,
                includeTrailingPartialTableRow: includeTrailingPartialTableRow,
                state: incrementalParseState
            )
            incrementalParseState = output.nextState
            return output.blocks
        }
        blocks = initialBlocks
        lastPublishedBlocksText = text
        lastBlockIncludePartialTableRow = includeTrailingPartialTableRow
        lastScheduledBlockText = text
        lastScheduledBlockFinal = includeTrailingPartialTableRow
        if initialBlocks.count > 1 {
            settledAtInitBlockIDs = Set(initialBlocks.dropLast().map(\.id))
        } else {
            settledAtInitBlockIDs = []
        }
        captureFrozenPrefixBoundary(blocks: initialBlocks, source: text)
    }

    // A synchronous correction must supersede an older table parse already in flight.
    private func supersedeBlockParse() {
        guard blockParseTask != nil else { return }
        blockParseGeneration &+= 1
        blockParseTask?.cancel()
        blockParseTask = nil
        pendingBlockParse = nil
    }

    private func scheduleBlockSplit(text: String, includeTrailingPartialTableRow: Bool) {
        if let lastScheduledBlockText,
           lastScheduledBlockFinal == includeTrailingPartialTableRow,
           Self.sameSource(lastScheduledBlockText, text) {
            return
        }
        lastScheduledBlockText = text
        lastScheduledBlockFinal = includeTrailingPartialTableRow

        // Fast synchronous path: no table detected and no CR, so single text block O(delta) with zero Task hop.
        tableDetector.update(with: text)
        if !tableDetector.containsTable, !tableDetector.containsCarriageReturn {
            let parsed: [ChatStreamingMarkdownBlock] = tableDetector.hasNonWhitespace
                ? [ChatStreamingMarkdownBlock(id: "text-0", kind: .text(text))]
                : []
            supersedeBlockParse()
            resetFrozenPrefixBoundary()
            incrementalParseState = .init()
            lastBlockPublishAt = Date()
            publishBlocksPreservingSettled(parsed, text: text, isFinal: includeTrailingPartialTableRow)
            return
        }

        // Fast synchronous O(delta) path when preceding tables are frozen and only trailing text grows.
        if let incremental = tryIncrementalTrailingTextUpdate(for: text) {
            supersedeBlockParse()
            lastBlockPublishAt = Date()
            publishBlocksPreservingSettled(incremental, text: text, isFinal: includeTrailingPartialTableRow,
                                          preservedCount: frozenPrefixBlocks.count)
            return
        }

        pendingBlockParse = (text, includeTrailingPartialTableRow)
        guard blockParseTask == nil else { return }
        let generation = blockParseGeneration
        blockParseTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if generation == self.blockParseGeneration {
                    self.blockParseTask = nil
                    self.updatePendingRevealState()
                }
            }
            while !Task.isCancelled, let next = self.pendingBlockParse {
                self.pendingBlockParse = nil

                let elapsed = Date().timeIntervalSince(self.lastBlockPublishAt)
                let interval = self.blockPublishInterval(for: next.text)
                if elapsed < interval && !next.includeTrailingPartialTableRow {
                    do {
                        try await Task.sleep(nanoseconds: UInt64((interval - elapsed) * 1_000_000_000))
                    } catch {
                        return
                    }
                    guard !Task.isCancelled else { return }
                }
                let target = self.pendingBlockParse ?? next
                self.pendingBlockParse = nil

                self.tableDetector.update(with: target.text)
                if !self.tableDetector.containsTable, !self.tableDetector.containsCarriageReturn {
                    let parsed: [ChatStreamingMarkdownBlock] = self.tableDetector.hasNonWhitespace
                        ? [ChatStreamingMarkdownBlock(id: "text-0", kind: .text(target.text))]
                        : []
                    self.lastBlockPublishAt = Date()
                    self.publishBlocksPreservingSettled(parsed, text: target.text, isFinal: target.includeTrailingPartialTableRow)
                    continue
                }

                if let incremental = self.tryIncrementalTrailingTextUpdate(for: target.text) {
                    self.lastBlockPublishAt = Date()
                    self.publishBlocksPreservingSettled(incremental, text: target.text, isFinal: target.includeTrailingPartialTableRow)
                    continue
                }

                let snapshot = self.incrementalParseState
                let output = await Task.detached(priority: .userInitiated) {
                    ChatPerfTrace.measure("MarkdownBlockSplit", count: { target.text.utf16.count }) {
                        ChatStreamingMarkdownBlockParser.parseIncremental(
                            in: target.text,
                            includeTrailingPartialTableRow: target.includeTrailingPartialTableRow,
                            state: snapshot
                        )
                    }
                }.value
                guard !Task.isCancelled, generation == self.blockParseGeneration else { return }
                self.incrementalParseState = output.nextState
                self.lastBlockPublishAt = Date()
                self.publishBlocksPreservingSettled(output.blocks, text: target.text,
                    isFinal: target.includeTrailingPartialTableRow, preservedCount: output.preservedPrefixCount)
                self.captureFrozenPrefixBoundary(blocks: self.blocks, source: target.text)
            }
        }
    }

    private func blockPublishInterval(for text: String) -> TimeInterval {
        var isTableTail = false
        if let tail = blocks.last, case .table = tail.kind {
            isTableTail = true
        }
        return ChatStreamingMarkdownBlockController.publishInterval(
            utf16Length: text.utf16.count,
            isTableTail: isTableTail
        )
    }

    private func publishBlocksPreservingSettled(
        _ parsed: [ChatStreamingMarkdownBlock],
        text: String,
        isFinal: Bool,
        preservedCount: Int = 0
    ) {
        var merged = parsed
        var changed = merged.count != blocks.count
        let prefix = min(preservedCount, blocks.count, merged.count)
        for index in prefix..<merged.count {
            if index < blocks.count, blocks[index] == merged[index] {
                merged[index] = blocks[index]
            } else {
                changed = true
            }
        }
        guard changed || (isFinal && lastPublishedBlocksText != text) else { return }
        lastPublishedBlocksText = text
        lastBlockIncludePartialTableRow = isFinal
        if changed {
            blocks = merged
        }
        reconcileBlockControllersAndSlots(forceReschedule: false, markHeightDirty: false,
                                          preservedCount: prefix)
        updatePendingRevealState()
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

    private static func sameSource(_ previous: String, _ next: String) -> Bool {
        previous.utf16.count == next.utf16.count && previous.utf8.count == next.utf8.count
            && ChatStreamingSourcePrefix.matches(previous, in: next, count: previous.utf8.count)
    }

    // MARK: - Block Controllers, Table-Aware Pacing & UIKit Slot Synchronization

    private func initiallyRevealedTextLength(for block: ChatStreamingMarkdownBlock, at blockIndex: Int) -> Int {
        guard case .text(let content) = block.kind else { return 0 }
        if settledAtInitBlockIDs.contains(block.id) {
            return content.utf16.count
        }
        let hasPrecedingTable = blocks[..<blockIndex].contains { preceding in
            if case .table = preceding.kind { return true }
            return false
        }
        if !hasPrecedingTable {
            return content.utf16.count
        }
        return 0
    }

    private func effectiveBlockConfig(isPacingReveal: Bool) -> SwiftStreamingMarkdown.MarkdownRenderConfig {
        let reduceMotion = currentEnv?.reduceMotion ?? false
        if !currentConfig.shouldAnimateText && isPacingReveal && !reduceMotion {
            return currentConfig
                .withShouldAnimateText(value: true)
                .withAnimatesAppendedTailAsUnit(value: true)
        }
        return currentConfig
    }

    private func reconcileBlockControllersAndSlots(forceReschedule: Bool, markHeightDirty: Bool, preservedCount: Int = 0) {
        let activeIDs = Set(blocks.map(\.id))
        for obsoleteID in Array(blockStatesByID.keys) where !activeIDs.contains(obsoleteID) {
            if let removed = blockStatesByID.removeValue(forKey: obsoleteID) {
                removed.pacingTask?.cancel()
                removed.markdownController.cancelInFlightParseOnDisappear()
                removed.markdownController.onSnapshotPublished = nil
            }
        }

        let reduceMotion = (currentEnv?.reduceMotion ?? false) || currentImperativeReduceMotion
        let useInternalTablePacing = (currentPacesTextBlocks || imperativeTableModeActive)
            && !reduceMotion
            && !currentSegmentedBlockEntrance
        let lastBlockID = blocks.last?.id

        for (blockIndex, block) in blocks.enumerated() {
            let isTailBlock = block.id == lastBlockID
            // Leave the boundary block live: its tail coordinator may need detaching.
            if blockIndex + 1 < preservedCount, let existing = blockStatesByID[block.id],
               !existing.isInternallyPacing { continue }
            switch block.kind {
            case .text(let content):
                var state: BlockState
                if let existing = blockStatesByID[block.id] {
                    state = existing
                } else {
                    let mdController = ChatStableStreamingMarkdownController()
                    let blockID = block.id
                    mdController.onSnapshotPublished = { [weak self] in
                        self?.handleMarkdownSnapshotPublished(blockID: blockID)
                    }
                    let initialRevealed = useInternalTablePacing
                        ? initiallyRevealedTextLength(for: block, at: blockIndex)
                        : content.utf16.count
                    let shouldPace = useInternalTablePacing
                        && ((currentLiveStreaming && isTailBlock) || initialRevealed < content.utf16.count)
                    state = BlockState(
                        id: block.id,
                        isTable: false,
                        markdownController: mdController,
                        pacedUTF16Count: shouldPace ? initialRevealed : content.utf16.count,
                        isInternallyPacing: shouldPace,
                        targetContent: content,
                        internalTailCoordinator: shouldPace ? ChatStreamingTailCoordinator() : nil,
                        lastTickUptime: nil,
                        pacingTask: nil
                    )
                }

                state.targetContent = content
                if !useInternalTablePacing {
                    state.pacingTask?.cancel()
                    state.pacingTask = nil
                    state.isInternallyPacing = false
                    state.pacedUTF16Count = content.utf16.count
                    state.internalTailCoordinator = nil
                } else {
                    if currentLiveStreaming && isTailBlock && !state.isInternallyPacing
                        && state.pacedUTF16Count < content.utf16.count {
                        state.isInternallyPacing = true
                    }
                    if state.isInternallyPacing && state.internalTailCoordinator == nil {
                        state.internalTailCoordinator = ChatStreamingTailCoordinator()
                    }
                }
                blockStatesByID[block.id] = state

                if state.isInternallyPacing {
                    startInternalPacingIfNeeded(blockID: block.id)
                    let revealed = ChatStreamingRevealTiming.slicedPrefix(
                        of: content,
                        utf16Count: min(state.pacedUTF16Count, content.utf16.count)
                    )
                    scheduleMarkdownParseForTextBlock(
                        blockID: block.id,
                        text: revealed,
                        config: effectiveBlockConfig(isPacingReveal: true),
                        tailCoordinator: state.internalTailCoordinator,
                        forceReschedule: forceReschedule
                    )
                } else {
                    let blockCoordinator: ChatStreamingTailCoordinator? =
                        (isTailBlock && !useInternalTablePacing && currentLiveStreaming)
                            ? outerTailCoordinator
                            : nil
                    scheduleMarkdownParseForTextBlock(
                        blockID: block.id,
                        text: content,
                        config: effectiveBlockConfig(isPacingReveal: false),
                        tailCoordinator: blockCoordinator,
                        forceReschedule: forceReschedule
                    )
                }

            case .table(let table):
                let state: BlockState
                if let existing = blockStatesByID[block.id] {
                    state = existing
                } else {
                    let mdController = ChatStableStreamingMarkdownController()
                    let blockID = block.id
                    mdController.onSnapshotPublished = { [weak self] in
                        self?.handleMarkdownSnapshotPublished(blockID: blockID)
                    }
                    state = BlockState(
                        id: block.id,
                        isTable: true,
                        markdownController: mdController,
                        pacedUTF16Count: table.markdown.utf16.count,
                        isInternallyPacing: false,
                        targetContent: table.markdown,
                        internalTailCoordinator: nil,
                        lastTickUptime: nil,
                        pacingTask: nil
                    )
                    blockStatesByID[block.id] = state
                }
                scheduleMarkdownParseForTableBlock(
                    blockID: block.id,
                    markdown: table.markdown,
                    config: currentConfig,
                    forceReschedule: forceReschedule
                )
            }
        }

        syncAllSlots(markHeightDirty: markHeightDirty, preservedCount: max(0, preservedCount - 1))
    }

    private func scheduleMarkdownParseForTextBlock(
        blockID: String,
        text: String,
        config: SwiftStreamingMarkdown.MarkdownRenderConfig,
        tailCoordinator: ChatStreamingTailCoordinator?,
        forceReschedule: Bool
    ) {
        guard let state = blockStatesByID[blockID] else { return }
        let cacheIdentity = currentRenderCacheNamespace.map { "\($0):\(blockID)" }
        let visualHash = ChatStableStreamingMarkdownController.cachedVisualConfigHash(for: config)
        let segmentedEntranceNamespace = currentSegmentedBlockEntrance
            ? (cacheIdentity ?? currentStreamingGraphMessageID ?? currentEnv?.layoutInvalidationID)
            : nil
        let readinessMessageID = currentSegmentedBlockEntrance
            ? (currentStreamingGraphMessageID ?? currentEnv?.layoutInvalidationID)
            : nil
        let key = ChatStableStreamingMarkdownParseKey(
            text: text,
            animate: config.shouldAnimateText,
            configHash: visualHash,
            cacheIdentity: cacheIdentity,
            hasTailCoordinator: tailCoordinator != nil,
            segmentedEntranceNamespace: segmentedEntranceNamespace,
            segmentedCardEntranceKey: currentSegmentedCardEntranceKey,
            preservesRenderedTable: false
        )
        if forceReschedule {
            state.markdownController.scheduleParse(
                text: text,
                config: config,
                cacheIdentity: cacheIdentity,
                tailCoordinator: tailCoordinator,
                readinessMessageID: readinessMessageID,
                segmentedEntranceNamespace: segmentedEntranceNamespace,
                segmentedCardEntranceKey: currentSegmentedCardEntranceKey,
                preservesRenderedTable: false,
                deferReadinessPublish: true
            )
        } else {
            state.markdownController.scheduleParseIfNeeded(
                key: key,
                text: text,
                config: config,
                cacheIdentity: cacheIdentity,
                tailCoordinator: tailCoordinator,
                readinessMessageID: readinessMessageID,
                segmentedEntranceNamespace: segmentedEntranceNamespace,
                segmentedCardEntranceKey: currentSegmentedCardEntranceKey,
                preservesRenderedTable: false
            )
        }
    }

    private func scheduleMarkdownParseForTableBlock(
        blockID: String,
        markdown: String,
        config: SwiftStreamingMarkdown.MarkdownRenderConfig,
        forceReschedule: Bool
    ) {
        guard let state = blockStatesByID[blockID] else { return }
        let cacheIdentity = currentRenderCacheNamespace.map { "\($0):\(blockID)" }
        let visualHash = ChatStableStreamingMarkdownController.cachedVisualConfigHash(for: config)
        let segmentedEntranceNamespace = currentSegmentedBlockEntrance
            ? (cacheIdentity ?? currentStreamingGraphMessageID ?? currentEnv?.layoutInvalidationID)
            : nil
        let readinessMessageID = currentSegmentedBlockEntrance
            ? (currentStreamingGraphMessageID ?? currentEnv?.layoutInvalidationID)
            : nil
        let key = ChatStableStreamingMarkdownParseKey(
            text: markdown,
            animate: config.shouldAnimateText,
            configHash: visualHash,
            cacheIdentity: cacheIdentity,
            hasTailCoordinator: false,
            segmentedEntranceNamespace: segmentedEntranceNamespace,
            segmentedCardEntranceKey: currentSegmentedCardEntranceKey,
            preservesRenderedTable: true
        )
        if forceReschedule {
            state.markdownController.scheduleParse(
                text: markdown,
                config: config,
                cacheIdentity: cacheIdentity,
                tailCoordinator: nil,
                readinessMessageID: readinessMessageID,
                segmentedEntranceNamespace: segmentedEntranceNamespace,
                segmentedCardEntranceKey: currentSegmentedCardEntranceKey,
                preservesRenderedTable: true,
                deferReadinessPublish: true
            )
        } else {
            state.markdownController.scheduleParseIfNeeded(
                key: key,
                text: markdown,
                config: config,
                cacheIdentity: cacheIdentity,
                tailCoordinator: nil,
                readinessMessageID: readinessMessageID,
                segmentedEntranceNamespace: segmentedEntranceNamespace,
                segmentedCardEntranceKey: currentSegmentedCardEntranceKey,
                preservesRenderedTable: true
            )
        }
    }

    // MARK: - Internal Post-Table Text Block Pacer

    private func startInternalPacingIfNeeded(blockID: String) {
        guard var state = blockStatesByID[blockID],
              state.isInternallyPacing,
              state.pacingTask == nil else {
            return
        }
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if !Task.isCancelled, var finished = self.blockStatesByID[blockID] {
                    finished.pacingTask = nil
                    self.blockStatesByID[blockID] = finished
                }
                self.updatePendingRevealState()
            }
            let tickSeconds = Double(ChatStreamingRevealTiming.tickNanos) / 1_000_000_000
            let maxCatchUpTicks = ChatStreamingRevealTiming.maxCatchUpTicksPerWake
            let maxCreditWindow = Double(maxCatchUpTicks) * tickSeconds
            while !Task.isCancelled {
                guard var current = self.blockStatesByID[blockID],
                      current.isInternallyPacing else { return }
                let targetText = current.targetContent
                let totalUTF16 = targetText.utf16.count
                let isBlockStillStreaming = self.currentLiveStreaming && self.blocks.last?.id == blockID
                if current.pacedUTF16Count >= totalUTF16 {
                    current.lastTickUptime = nil
                    if !isBlockStillStreaming {
                        current.internalTailCoordinator?.setGatesHeightByLineCount(false)
                        current.isInternallyPacing = false
                        self.blockStatesByID[blockID] = current
                        self.scheduleMarkdownParseForTextBlock(
                            blockID: blockID,
                            text: targetText,
                            config: self.effectiveBlockConfig(isPacingReveal: false),
                            tailCoordinator: nil,
                            forceReschedule: true
                        )
                        self.updatePendingRevealState()
                        return
                    }
                    self.blockStatesByID[blockID] = current
                    return
                }

                let now = ProcessInfo.processInfo.systemUptime
                let stepsToAdvance: Int
                if let lastTick = current.lastTickUptime {
                    let elapsed = now - lastTick
                    if elapsed < tickSeconds {
                        let remainingNanos = UInt64(max(1, (tickSeconds - elapsed) * 1_000_000_000))
                        try? await Task.sleep(nanoseconds: remainingNanos)
                        guard !Task.isCancelled else { return }
                        guard let refreshed = self.blockStatesByID[blockID],
                              refreshed.isInternallyPacing else { return }
                        current = refreshed
                    }
                    let wakeUptime = ProcessInfo.processInfo.systemUptime
                    let totalElapsed = max(0, wakeUptime - lastTick)
                    let dueTicks = max(1, Int(totalElapsed / tickSeconds))
                    stepsToAdvance = min(maxCatchUpTicks, dueTicks)
                    let advancedSeconds = Double(stepsToAdvance) * tickSeconds
                    current.lastTickUptime = max(lastTick + advancedSeconds, wakeUptime - maxCreditWindow)
                } else {
                    stepsToAdvance = 1
                    current.lastTickUptime = now
                }

                let refreshedTarget = current.targetContent
                let refreshedTotal = refreshedTarget.utf16.count
                let currentUTF16 = min(current.pacedUTF16Count, refreshedTotal)
                var nextUTF16 = currentUTF16
                for _ in 0..<stepsToAdvance {
                    guard nextUTF16 < refreshedTotal else { break }
                    let candidate = ChatStreamingRevealTiming.nextStepUTF16Offset(
                        in: refreshedTarget,
                        fromUTF16Offset: nextUTF16
                    )
                    if candidate <= nextUTF16 {
                        nextUTF16 = refreshedTotal
                        break
                    }
                    nextUTF16 = min(candidate, refreshedTotal)
                }
                let stillStreaming = self.currentLiveStreaming && self.blocks.last?.id == blockID
                let reachedTerminalEnd = !stillStreaming && nextUTF16 >= refreshedTotal
                let appendResult = current.internalTailCoordinator?.tryDirectAppend(
                    in: refreshedTarget,
                    from: currentUTF16,
                    to: nextUTF16,
                    suppressIntrinsicInvalidation: false
                ) ?? .notAppended
                current.pacedUTF16Count = nextUTF16
                if reachedTerminalEnd {
                    current.internalTailCoordinator?.setGatesHeightByLineCount(false)
                    current.isInternallyPacing = false
                }
                self.blockStatesByID[blockID] = current
                ChatRenderProbe.record("pacer-tick")

                if appendResult == .appendedSameLine && !reachedTerminalEnd {
                    // Direct-append stayed on the same line: zero Markdown re-parse or layout.
                } else if appendResult == .appendedHeightChanged && !reachedTerminalEnd {
                    self.invalidateLastSlotHeight(forBlockID: blockID)
                } else {
                    let revealed = ChatStreamingRevealTiming.slicedPrefix(of: refreshedTarget, utf16Count: nextUTF16)
                    self.scheduleMarkdownParseForTextBlock(
                        blockID: blockID,
                        text: revealed,
                        config: self.effectiveBlockConfig(isPacingReveal: !reachedTerminalEnd),
                        tailCoordinator: reachedTerminalEnd ? nil : current.internalTailCoordinator,
                        forceReschedule: reachedTerminalEnd
                    )
                }

                if reachedTerminalEnd {
                    self.updatePendingRevealState()
                    return
                }
                if current.pacedUTF16Count >= current.targetContent.utf16.count {
                    current.lastTickUptime = nil
                    self.blockStatesByID[blockID] = current
                    if stillStreaming {
                        return
                    }
                }
                try? await Task.sleep(nanoseconds: ChatStreamingRevealTiming.tickNanos)
            }
        }
        state.pacingTask = task
        blockStatesByID[blockID] = state
    }

    private func flushAllInternalPacingImmediately() {
        for blockID in Array(blockStatesByID.keys) {
            guard var state = blockStatesByID[blockID], state.isInternallyPacing else { continue }
            state.pacingTask?.cancel()
            state.pacingTask = nil
            state.isInternallyPacing = false
            state.pacedUTF16Count = state.targetContent.utf16.count
            state.internalTailCoordinator?.setGatesHeightByLineCount(false)
            state.internalTailCoordinator = nil
            blockStatesByID[blockID] = state
            // A newly drained block can already precede a later table. It now looks
            // settled to the prefix fast path, so commit any remaining text here.
            if !state.markdownController.hasRendered(state.targetContent) {
                scheduleMarkdownParseForTextBlock(
                    blockID: blockID, text: state.targetContent, config: currentConfig,
                    tailCoordinator: nil, forceReschedule: true
                )
            }
        }
    }

    // MARK: - Snapshot Sync & UIKit Layout

    private func handleMarkdownSnapshotPublished(blockID: String) {
        syncAllSlots(markHeightDirty: false, publishedBlockID: blockID)
        updatePendingRevealState()
    }

    private func invalidateLastSlotHeight(forBlockID blockID: String) {
        if let lastKey = orderedSlotKeys.last(where: { $0.blockID == blockID }),
           let slot = slotsByKey[lastKey] {
            slot.isHeightDirty = true
            remeasureAndNotifyHeightChangeIfNeeded()
        }
    }

    private func syncAllSlots(markHeightDirty: Bool, preservedCount: Int = 0, publishedBlockID: String? = nil) {
        guard let hostView, let env = currentEnv else { return }

        let animatesSegmentedBlocks = currentSegmentedBlockEntrance
            && (currentSegmentedCardEntranceKey.map { ChatSegmentedBubbleReadiness.shared.isCardReady($0) } ?? true)

        var nextKeys: [NativeStreamingSlotKey] = []
        nextKeys.reserveCapacity(max(orderedSlotKeys.count, blocks.count + 2))
        var anySlotGeometryChanged = markHeightDirty

        let lastBlockID = blocks.last?.id
        var oldIndex = 0
        for (index, block) in blocks.enumerated() {
            guard let state = blockStatesByID[block.id] else { continue }
            let isUnchanged = publishedBlockID.map { $0 != block.id } ?? (index < preservedCount && !state.isInternallyPacing)
            if isUnchanged && !currentSegmentedBlockEntrance {
                while oldIndex < orderedSlotKeys.count && orderedSlotKeys[oldIndex].blockID == block.id {
                    let key = orderedSlotKeys[oldIndex]
                    // Tables enable row accessibility positions when animation ends.
                    // Keep their original content and measured geometry.
                    if state.isTable, let slot = slotsByKey[key],
                       slot.box.config.shouldAnimateText != currentConfig.shouldAnimateText {
                        slot.box.config = currentConfig
                        slot.box.usesLayerBackedTableAnimation = currentConfig.shouldAnimateText
                    }
                    nextKeys.append(key)
                    oldIndex += 1
                }
                continue
            }
            while oldIndex < orderedSlotKeys.count && orderedSlotKeys[oldIndex].blockID == block.id {
                oldIndex += 1
            }
            let isTailBlock = block.id == lastBlockID
            let blockText: String
            let blockConfig: SwiftStreamingMarkdown.MarkdownRenderConfig
            let preservesRenderedTable: Bool
            let blockTailSink: SwiftStreamingMarkdown.MarkdownStreamingTailSink?

            switch block.kind {
            case .text(let content):
                preservesRenderedTable = false
                if state.isInternallyPacing {
                    blockText = ChatStreamingRevealTiming.slicedPrefix(
                        of: content,
                        utf16Count: min(state.pacedUTF16Count, content.utf16.count)
                    )
                    blockConfig = effectiveBlockConfig(isPacingReveal: true)
                    blockTailSink = state.internalTailCoordinator != nil ? state.markdownController.tailSink : nil
                } else {
                    blockText = content
                    blockConfig = effectiveBlockConfig(isPacingReveal: false)
                    let usesOuterTail = isTailBlock && !currentPacesTextBlocks && !imperativeTableModeActive
                        && currentLiveStreaming && outerTailCoordinator != nil
                    blockTailSink = usesOuterTail ? state.markdownController.tailSink : nil
                }
            case .table(let table):
                preservesRenderedTable = true
                blockText = table.markdown
                blockConfig = currentConfig
                blockTailSink = nil
            }

            let visualHash = ChatStableStreamingMarkdownController.cachedVisualConfigHash(for: blockConfig)
            let cacheIdentity = currentRenderCacheNamespace.map { "\($0):\(block.id)" }
            let resolution = state.markdownController.resolution(
                for: blockText,
                config: blockConfig,
                visualConfigHash: visualHash,
                cacheIdentity: cacheIdentity,
                preservesRenderedTable: preservesRenderedTable
            )
            let frozenConfig = state.markdownController.frozenConfig(for: blockConfig, visualConfigHash: visualHash)
            let tailAnimateInitialText = !resolution.suppressesInitialFade
                && (!currentBubbleOwnsInitialTextFade || preservesRenderedTable)
            let baseSegmentedNS = currentSegmentedBlockEntrance
                ? (cacheIdentity ?? currentStreamingGraphMessageID ?? env.layoutInvalidationID)
                : nil

            let resolvedChunks = buildRenderedChunks(
                resolution: resolution,
                text: blockText,
                config: blockConfig,
                preservesRenderedTable: preservesRenderedTable
            )

            for chunk in resolvedChunks {
                let slotKey = NativeStreamingSlotKey(blockID: block.id, chunkID: chunk.id)
                nextKeys.append(slotKey)
                let chunkConfig = chunk.isFrozen ? frozenConfig : blockConfig
                let chunkAnimateInitial = chunk.isFrozen ? false : tailAnimateInitialText
                let chunkLayerTable = chunk.isFrozen ? false : blockConfig.shouldAnimateText
                let chunkTailSink = chunk.isFrozen ? nil : blockTailSink
                let chunkNS = ChatStableStreamingMarkdownController.chunkNamespace(
                    base: baseSegmentedNS,
                    chunkID: chunk.id
                )

                if let existing = slotsByKey[slotKey] {
                    let generationChanged = existing.lastRenderGeneration != chunk.generation
                        || existing.lastPlaceholderUTF16Count != chunk.placeholderUTF16Count
                        || existing.lastVisualConfigHash != visualHash

                    // A tail publish increments the generation of the whole document, even
                    // when a frozen chunk still owns exactly the same renderable.
                    if existing.box.renderable != chunk.renderable {
                        existing.box.renderable = chunk.renderable
                        existing.isHeightDirty = true
                        existing.pendingFlushHeightInvalidation = true
                        existing.host.view.setNeedsLayout()
                        anySlotGeometryChanged = true
                    }
                    if existing.box.config != chunkConfig {
                        existing.box.config = chunkConfig
                        if existing.lastVisualConfigHash != visualHash {
                            existing.isHeightDirty = true
                            existing.pendingFlushHeightInvalidation = true
                            existing.host.view.setNeedsLayout()
                            anySlotGeometryChanged = true
                        }
                    }
                    if existing.box.animateInitialText != chunkAnimateInitial {
                        existing.box.animateInitialText = chunkAnimateInitial
                    }
                    if existing.box.usesLayerBackedTableAnimation != chunkLayerTable {
                        existing.box.usesLayerBackedTableAnimation = chunkLayerTable
                    }
                    if existing.box.animatesSegmentedBlocks != animatesSegmentedBlocks {
                        existing.box.animatesSegmentedBlocks = animatesSegmentedBlocks
                    }
                    if existing.box.segmentedEntranceNamespace != chunkNS {
                        existing.box.segmentedEntranceNamespace = chunkNS
                    }
                    if existing.box.tailSink !== chunkTailSink {
                        existing.box.tailSink = chunkTailSink
                    }
                    if generationChanged {
                        existing.lastRenderGeneration = chunk.generation
                        existing.lastPlaceholderUTF16Count = chunk.placeholderUTF16Count
                        existing.lastVisualConfigHash = visualHash
                    }
                    existing.isFrozen = chunk.isFrozen
                } else {
                    let box = NativeStreamingChunkBox(
                        renderable: chunk.renderable,
                        config: chunkConfig,
                        animateInitialText: chunkAnimateInitial,
                        usesLayerBackedTableAnimation: chunkLayerTable,
                        animatesSegmentedBlocks: animatesSegmentedBlocks,
                        segmentedEntranceNamespace: chunkNS,
                        tailSink: chunkTailSink,
                        env: env
                    )
                    let initialSlotWidth = hostView.bounds.width > 0 ? hostView.bounds.width : lastMeasuredWidth
                    let slot = NativeStreamingChunkSlot(
                        key: slotKey,
                        box: box,
                        initialWidth: initialSlotWidth,
                        onHeightChanged: { [weak self] height in
                            self?.handleSlotObservedHeightChanged(key: slotKey, height: height)
                        }
                    )
                    slot.isFrozen = chunk.isFrozen
                    slot.lastRenderGeneration = chunk.generation
                    slot.lastPlaceholderUTF16Count = chunk.placeholderUTF16Count
                    slot.lastVisualConfigHash = visualHash
                    slot.isHeightDirty = true
                    slotsByKey[slotKey] = slot
                    hostView.addSubview(slot.host.view)
                    anySlotGeometryChanged = true
                }
            }
        }

        let activeKeySet = Set(nextKeys)
        for obsoleteKey in Array(slotsByKey.keys) where !activeKeySet.contains(obsoleteKey) {
            if let removed = slotsByKey.removeValue(forKey: obsoleteKey) {
                removed.host.view.removeFromSuperview()
                anySlotGeometryChanged = true
            }
        }
        if orderedSlotKeys != nextKeys {
            orderedSlotKeys = nextKeys
            anySlotGeometryChanged = true
        }

        if anySlotGeometryChanged {
            remeasureAndNotifyHeightChangeIfNeeded()
        }
    }

    private struct ResolvedChunkItem {
        let id: String
        let renderable: SwiftStreamingMarkdown.RenderableDocument
        let isFrozen: Bool
        let generation: UInt64
        let placeholderUTF16Count: Int
    }

    private func buildRenderedChunks(
        resolution: ChatStableStreamingMarkdownController.Resolution,
        text: String,
        config: SwiftStreamingMarkdown.MarkdownRenderConfig,
        preservesRenderedTable: Bool
    ) -> [ResolvedChunkItem] {
        if resolution.frozenChunks.isEmpty {
            if let tailRenderable = resolution.tailRenderable {
                guard tailRenderable != SwiftStreamingMarkdown.RenderableDocument.empty else { return [] }
                return [ResolvedChunkItem(
                    id: resolution.tailChunkID,
                    renderable: tailRenderable,
                    isFrozen: false,
                    generation: resolution.cacheGeneration,
                    placeholderUTF16Count: 0
                )]
            }
            let holdsPlaceholderForMarkdownSyntax = currentBubbleOwnsInitialTextFade
                && !currentSegmentedBlockEntrance
                && !preservesRenderedTable
                && !ChatStableStreamingMarkdownController.isPlainTextSafeForPlaceholder(text)
            if currentSegmentedBlockEntrance
                || holdsPlaceholderForMarkdownSyntax
                || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return []
            }
            let placeholder = SwiftStreamingMarkdown.RenderableDocument(
                plainText: text,
                id: "0",
                config: config,
                splittingParagraphsOnBlankLines: true
            )
            return [ResolvedChunkItem(
                id: resolution.tailChunkID,
                renderable: placeholder,
                isFrozen: false,
                generation: 0,
                placeholderUTF16Count: text.utf16.count
            )]
        }

        var result: [ResolvedChunkItem] = []
        result.reserveCapacity(resolution.frozenChunks.count + 1)
        for frozen in resolution.frozenChunks {
            result.append(ResolvedChunkItem(
                id: frozen.id,
                renderable: frozen.renderable,
                isFrozen: true,
                generation: resolution.cacheGeneration,
                placeholderUTF16Count: 0
            ))
        }
        if let tailRenderable = resolution.tailRenderable,
           tailRenderable != SwiftStreamingMarkdown.RenderableDocument.empty {
            result.append(ResolvedChunkItem(
                id: resolution.tailChunkID,
                renderable: tailRenderable,
                isFrozen: false,
                generation: resolution.cacheGeneration,
                placeholderUTF16Count: 0
            ))
        }
        return result
    }

    func measureSize(forWidth width: CGFloat) -> CGSize {
        lastMeasuredWidth = width
        let totalHeight = computeTotalHeight(forWidth: width)
        hostView?.updateReportedHeight(totalHeight, invalidateIntrinsic: false)
        return CGSize(width: width, height: totalHeight)
    }

    func layoutSlots(in bounds: CGRect) {
        let width = bounds.width > 0 ? bounds.width : lastMeasuredWidth
        guard width > 0, width.isFinite else { return }
        lastMeasuredWidth = width
        let spacing = currentConfig.blockSpacing
        var y: CGFloat = 0
        for (index, key) in orderedSlotKeys.enumerated() {
            guard let slot = slotsByKey[key] else { continue }
            let h = slot.measureHeight(forWidth: width)
            let frame = CGRect(x: 0, y: y, width: width, height: h)
            if slot.host.view.frame != frame {
                slot.host.view.frame = frame
            }
            y += h
            if index + 1 < orderedSlotKeys.count {
                y += spacing
            }
        }
        if let hostView, abs(y - hostView.reportedTotalHeight) > 0.5 {
            hostView.updateReportedHeight(y, invalidateIntrinsic: true)
            markRowDirtyIfNeeded()
        }
    }

    private func computeTotalHeight(forWidth width: CGFloat) -> CGFloat {
        guard !orderedSlotKeys.isEmpty else { return 0 }
        let spacing = currentConfig.blockSpacing
        var total: CGFloat = 0
        for (index, key) in orderedSlotKeys.enumerated() {
            guard let slot = slotsByKey[key] else { continue }
            total += slot.measureHeight(forWidth: width)
            if index + 1 < orderedSlotKeys.count {
                total += spacing
            }
        }
        return total
    }

    private func remeasureAndNotifyHeightChangeIfNeeded() {
        guard let hostView else { return }
        let width = hostView.bounds.width > 0 ? hostView.bounds.width : lastMeasuredWidth
        guard width > 0, width.isFinite else {
            hostView.setNeedsLayout()
            hostView.invalidateIntrinsicContentSize()
            markRowDirtyIfNeeded()
            return
        }
        let newHeight = computeTotalHeight(forWidth: width)
        let heightChanged = abs(newHeight - hostView.reportedTotalHeight) > 0.5
        if heightChanged {
            hostView.updateReportedHeight(newHeight, invalidateIntrinsic: true)
            markRowDirtyIfNeeded()
        } else {
            // Same height (e.g. inline bold/code formatting without wrapping): lay out in place,
            // zero outer SwiftUI layout invalidation.
            hostView.setNeedsLayout()
        }
    }

    private func markRowDirtyIfNeeded() {
        guard let invID = currentEnv?.layoutInvalidationID,
              invID != ChatTimelineRowLayoutInvalidation.graphHostContainedID else {
            return
        }
        ChatTimelineRowLayoutInvalidation.markRowDirty(invID)
    }

    private func handleSlotObservedHeightChanged(key: NativeStreamingSlotKey, height: CGFloat) {
        guard let hostView, let slot = slotsByKey[key] else { return }
        let width = hostView.bounds.width > 0 ? hostView.bounds.width : lastMeasuredWidth
        let changed = slot.applyObservedHeight(height, containerWidth: width)
        guard changed || abs(computeTotalHeight(forWidth: max(1, width)) - hostView.reportedTotalHeight) > 0.5 else {
            return
        }
        let effectiveWidth = width > 0 ? width : slot.measuredWidth
        let newHeight = effectiveWidth > 0
            ? computeTotalHeight(forWidth: effectiveWidth)
            : computeObservedTotalHeight()
        if abs(newHeight - hostView.reportedTotalHeight) > 0.5 {
            hostView.updateReportedHeight(newHeight, invalidateIntrinsic: true)
            hostView.setNeedsLayout()
            markRowDirtyIfNeeded()
        } else {
            hostView.setNeedsLayout()
        }
    }

    private func computeObservedTotalHeight() -> CGFloat {
        guard !orderedSlotKeys.isEmpty else { return 0 }
        let spacing = currentConfig.blockSpacing
        var total: CGFloat = 0
        for (index, key) in orderedSlotKeys.enumerated() {
            guard let slot = slotsByKey[key] else { continue }
            total += slot.liveObservedHeight ?? slot.cachedHeight
            if index + 1 < orderedSlotKeys.count {
                total += spacing
            }
        }
        return total
    }

    private func updatePendingRevealState() {
        let pending = hasPendingInternalWork
        if lastReportedPendingReveal != pending {
            lastReportedPendingReveal = pending
            // Synchronous fast paths can run inside updateUIView. Only the latest
            // pending state may cross back into SwiftUI, after the current transaction.
            DispatchQueue.main.async { [weak self] in
                guard let self, self.lastReportedPendingReveal == pending else { return }
                self.onPendingRevealChanged?(pending)
            }
        }
        if !pending {
            onInternalWorkSettled?()
        }
    }
}
