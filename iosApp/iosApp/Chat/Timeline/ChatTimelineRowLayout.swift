import SwiftUI
import SwiftStreamingMarkdown

enum ChatTimelineRowLayoutInvalidation {
    /// 流式图宿主（`ChatStreamingGraphHost`）内部子树专用失效哨兵 ID。
    /// 宿主内部由 `SizedView` 自主跟踪自然高度并在实际高度变化（> 0.5pt）时显式标脏外层行，
    /// 因此内部 `ParagraphUIView` / Markdown 子树透传该哨兵时必须直接忽略——绝不可传 `nil` 或 `""`，
    /// 否则会落入全局 `unscopedGeneration` 分支清空所有历史行布局缓存。
    static let graphHostContainedID = "__chat_streaming_graph_host__"
    private struct RowGeneration {
        var count: UInt64 = 0
        var remeasureOnChildUpdate = false
    }
    nonisolated(unsafe) private static var isHookInstalled = false
    nonisolated(unsafe) private static var unscopedGeneration: UInt64 = 0
    nonisolated(unsafe) private static var rowGenerations: [String: RowGeneration] = [:]
    nonisolated(unsafe) private static var hasAnyRemeasureOnChildUpdate = false
    #if DEBUG
    nonisolated(unsafe) static var placedRowBounds: [String: CGRect] = [:]
    nonisolated(unsafe) static var placedSubAgentCardSizes: [String: CGSize] = [:]
    nonisolated(unsafe) private static var subAgentCardToggleHandlers: [String: () -> Void] = [:]

    static func rowGenerationForTesting(_ messageID: String) -> UInt64 {
        rowGenerations[messageID]?.count ?? 0
    }

    static func unscopedGenerationForTesting() -> UInt64 {
        unscopedGeneration
    }

    static func registerSubAgentCardToggle(id: String?, action: @escaping () -> Void) {
        guard let id, !id.isEmpty else { return }
        subAgentCardToggleHandlers[id] = action
    }

    @discardableResult
    static func toggleSubAgentCard(_ id: String) -> Bool {
        guard let action = subAgentCardToggleHandlers[id] else { return false }
        action()
        return true
    }

    static func resetDebugGeometry() {
        placedRowBounds.removeAll()
        placedSubAgentCardSizes.removeAll()
        subAgentCardToggleHandlers.removeAll()
    }
    #endif

    static func installHookIfNeeded() {
        guard !isHookInstalled else { return }
        isHookInstalled = true
        ParagraphLayoutInvalidationHook.onInvalidate = { messageID in
            markRowDirty(messageID)
        }
    }

    static func markRowDirty(_ messageID: String?, remeasureOnChildUpdate: Bool = false) {
        installHookIfNeeded()
        if messageID == graphHostContainedID {
            return
        }
        guard let messageID, !messageID.isEmpty else {
            unscopedGeneration &+= 1
            return
        }
        if rowGenerations.count > 4_096, rowGenerations[messageID] == nil {
            rowGenerations.removeAll(keepingCapacity: true)
            hasAnyRemeasureOnChildUpdate = false
            unscopedGeneration &+= 1
        }
        rowGenerations[messageID, default: RowGeneration()].count &+= 1
        if remeasureOnChildUpdate {
            rowGenerations[messageID, default: RowGeneration()].remeasureOnChildUpdate = true
            hasAnyRemeasureOnChildUpdate = true
        }
    }

    static func remeasuresOnChildUpdate(_ messageID: String) -> Bool {
        // A native disclosure can change its measured height after the first invalidated pass.
        // Honor subsequent SwiftUI child updates for its row and containing history chunk.
        guard hasAnyRemeasureOnChildUpdate else { return false }
        return rowGenerations[messageID]?.remeasureOnChildUpdate == true
    }

    static func chunkRemeasuresOnChildUpdate(_ orderedMessageIDs: [String]) -> Bool {
        guard hasAnyRemeasureOnChildUpdate else { return false }
        return orderedMessageIDs.contains { rowGenerations[$0]?.remeasureOnChildUpdate == true }
    }

    static func currentToken(for messageID: String, layoutSignature: Int?) -> Int {
        installHookIfNeeded()
        let prefs = IOSChatRenderPreferences.shared
        var hasher = Hasher()
        hasher.combine(unscopedGeneration)
        hasher.combine(rowGenerations[messageID]?.count ?? 0)
        hasher.combine(layoutSignature)
        hasher.combine(prefs.fontScale)
        hasher.combine(prefs.chatFont)
        hasher.combine(prefs.agentName)
        hasher.combine(prefs.appLanguage)
        hasher.combine(prefs.replyDeliveryMode)
        return hasher.finalize()
    }

    static func currentChunkToken(orderedMessageIDs: [String], layoutSignature: Int?) -> Int {
        installHookIfNeeded()
        let prefs = IOSChatRenderPreferences.shared
        var hasher = Hasher()
        hasher.combine(unscopedGeneration)
        hasher.combine(orderedMessageIDs.count)
        for messageID in orderedMessageIDs {
            hasher.combine(rowGenerations[messageID]?.count ?? 0)
        }
        hasher.combine(layoutSignature)
        hasher.combine(prefs.fontScale)
        hasher.combine(prefs.chatFont)
        hasher.combine(prefs.agentName)
        hasher.combine(prefs.appLanguage)
        hasher.combine(prefs.replyDeliveryMode)
        return hasher.finalize()
    }
}

/// Chunk/section-level height cache so unchanged stable history chunks skip descending
/// `sizeThatFits` into their inner `VStack` and `ChatTimelineRowLayout` children.
struct ChatTimelineChunkLayout: Layout {
    var chunkID: String
    var orderedMessageIDs: [String]
    var tracksChunkInvalidation: Bool = true
    var layoutSignature: Int?
    var containsLastMessage = false

    struct Proposal: Hashable {
        let widthKey: Int?

        init(_ proposal: ProposedViewSize) {
            if let width = proposal.width, width > 0, width.isFinite {
                widthKey = Int((width * 10).rounded())
            } else {
                widthKey = nil
            }
        }
    }

    struct Cache {
        var sizes: [Proposal: CGSize] = [:]
        var lastFiniteSize: CGSize?
        var invalidationToken: Int?
    }

    func makeCache(subviews: Subviews) -> Cache {
        var cache = Cache()
        if tracksChunkInvalidation {
            cache.invalidationToken = ChatTimelineRowLayoutInvalidation.currentChunkToken(
                orderedMessageIDs: orderedMessageIDs,
                layoutSignature: layoutSignature
            )
        }
        return cache
    }

    func updateCache(_ cache: inout Cache, subviews: Subviews) {
        // A late reflow of the last bubble must also resize its enclosing chunk.
        if tracksChunkInvalidation, layoutSignature != nil, !containsLastMessage {
            let token = ChatTimelineRowLayoutInvalidation.currentChunkToken(
                orderedMessageIDs: orderedMessageIDs,
                layoutSignature: layoutSignature
            )
            if cache.invalidationToken == token, !cache.sizes.isEmpty,
               !ChatTimelineRowLayoutInvalidation.chunkRemeasuresOnChildUpdate(orderedMessageIDs) {
                return
            }
            cache.invalidationToken = token
        }
        cache.sizes.removeAll(keepingCapacity: true)
        cache.lastFiniteSize = nil
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) -> CGSize {
        guard let child = subviews.first else { return .zero }
        if tracksChunkInvalidation {
            let token = ChatTimelineRowLayoutInvalidation.currentChunkToken(
                orderedMessageIDs: orderedMessageIDs,
                layoutSignature: layoutSignature
            )
            if cache.invalidationToken != token {
                if !cache.sizes.isEmpty {
                    cache.sizes.removeAll(keepingCapacity: true)
                    cache.lastFiniteSize = nil
                }
                cache.invalidationToken = token
            }
        }
        if tracksChunkInvalidation, let proposedWidth = proposal.width {
            if proposedWidth <= 0 {
                return CGSize(width: 0, height: cache.lastFiniteSize?.height ?? 0)
            }
            if !proposedWidth.isFinite {
                return cache.lastFiniteSize ?? .zero
            }
        } else if tracksChunkInvalidation, proposal.width == nil, let lastFiniteSize = cache.lastFiniteSize {
            return lastFiniteSize
        }
        let key = Proposal(proposal)
        if let size = cache.sizes[key] { return size }
        let measurementProposal = (proposal.width != nil && proposal.width! > 0 && proposal.width!.isFinite)
            ? ProposedViewSize(width: proposal.width, height: nil)
            : proposal
        let size = child.sizeThatFits(measurementProposal)
        if tracksChunkInvalidation {
            cache.invalidationToken = ChatTimelineRowLayoutInvalidation.currentChunkToken(
                orderedMessageIDs: orderedMessageIDs,
                layoutSignature: layoutSignature
            )
        }
        cache.sizes[key] = size
        if let width = proposal.width, width > 0, width.isFinite {
            cache.lastFiniteSize = size
        }
        return size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) {
        subviews.first?.place(at: bounds.origin, anchor: .topLeading, proposal: proposal)
    }

    func explicitAlignment(
        of guide: HorizontalAlignment,
        in bounds: CGRect,
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout Cache
    ) -> CGFloat? {
        nil
    }

    func explicitAlignment(
        of guide: VerticalAlignment,
        in bounds: CGRect,
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout Cache
    ) -> CGFloat? {
        nil
    }
}

/// Reuse a row's measured size while its content and proposal are unchanged.
/// Unlike lazy history, this preserves both its exact height and mounted Markdown views.
struct ChatTimelineRowLayout: Layout {
    var messageID: String = "all"
    var tracksRowInvalidation: Bool = false
    var layoutSignature: Int?
    var isLastMessage = false

    struct Proposal: Hashable {
        let widthKey: Int?

        init(_ proposal: ProposedViewSize) {
            if let width = proposal.width, width > 0, width.isFinite {
                widthKey = Int((width * 10).rounded())
            } else {
                widthKey = nil
            }
        }
    }

    struct Cache {
        var sizes: [Proposal: CGSize] = [:]
        var lastFiniteSize: CGSize?
        var invalidationToken: Int?
    }

    func makeCache(subviews: Subviews) -> Cache {
        var cache = Cache()
        if tracksRowInvalidation {
            cache.invalidationToken = ChatTimelineRowLayoutInvalidation.currentToken(
                for: messageID,
                layoutSignature: layoutSignature
            )
        }
        return cache
    }

    func updateCache(_ cache: inout Cache, subviews: Subviews) {
        // The last bubble can finish laying out code or media after its message stops changing.
        if tracksRowInvalidation, layoutSignature != nil, !isLastMessage {
            let token = ChatTimelineRowLayoutInvalidation.currentToken(
                for: messageID,
                layoutSignature: layoutSignature
            )
            if cache.invalidationToken == token, !cache.sizes.isEmpty,
               !ChatTimelineRowLayoutInvalidation.remeasuresOnChildUpdate(messageID) {
                return
            }
            cache.invalidationToken = token
        }
        ChatRenderProbe.record("layout-invalidate", id: messageID)
        // SwiftUI invalidates on child changes, including asynchronous media/layout updates.
        cache.sizes.removeAll(keepingCapacity: true)
        cache.lastFiniteSize = nil
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) -> CGSize {
        ChatRenderProbe.record("layout-request", id: messageID)
        guard let row = subviews.first else { return .zero }
        if tracksRowInvalidation {
            let token = ChatTimelineRowLayoutInvalidation.currentToken(
                for: messageID,
                layoutSignature: layoutSignature
            )
            if cache.invalidationToken != token {
                if !cache.sizes.isEmpty {
                    ChatRenderProbe.record("layout-invalidate", id: messageID)
                    cache.sizes.removeAll(keepingCapacity: true)
                    cache.lastFiniteSize = nil
                }
                cache.invalidationToken = token
            }
        }
        if tracksRowInvalidation, let proposedWidth = proposal.width {
            if proposedWidth <= 0 {
                return CGSize(width: 0, height: cache.lastFiniteSize?.height ?? 0)
            }
            if !proposedWidth.isFinite {
                return cache.lastFiniteSize ?? .zero
            }
        } else if tracksRowInvalidation, proposal.width == nil, let lastFiniteSize = cache.lastFiniteSize {
            return lastFiniteSize
        }
        let key = Proposal(proposal)
        if let size = cache.sizes[key] { return size }
        ChatRenderProbe.record("layout-measure", id: messageID)
        let measurementProposal = (proposal.width != nil && proposal.width! > 0 && proposal.width!.isFinite)
            ? ProposedViewSize(width: proposal.width, height: nil)
            : proposal
        let size = ChatRenderProbe.measureUsIfSlow("us:row-height-measure", thresholdUs: 500) {
            row.sizeThatFits(measurementProposal)
        }
        if tracksRowInvalidation {
            cache.invalidationToken = ChatTimelineRowLayoutInvalidation.currentToken(
                for: messageID,
                layoutSignature: layoutSignature
            )
        }
        cache.sizes[key] = size
        if let width = proposal.width, width > 0, width.isFinite {
            cache.lastFiniteSize = size
        }
        return size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) {
        ChatRenderProbe.record("layout-place", id: messageID)
        #if DEBUG
        if !messageID.isEmpty, messageID != "all" {
            ChatTimelineRowLayoutInvalidation.placedRowBounds[messageID] = bounds
        }
        #endif
        ChatRenderProbe.measureUsIfSlow("us:row-layout-place", thresholdUs: 500) {
            subviews.first?.place(at: bounds.origin, anchor: .topLeading, proposal: proposal)
        }
    }

    func explicitAlignment(
        of guide: HorizontalAlignment,
        in bounds: CGRect,
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout Cache
    ) -> CGFloat? {
        nil
    }

    func explicitAlignment(
        of guide: VerticalAlignment,
        in bounds: CGRect,
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout Cache
    ) -> CGFloat? {
        nil
    }
}
