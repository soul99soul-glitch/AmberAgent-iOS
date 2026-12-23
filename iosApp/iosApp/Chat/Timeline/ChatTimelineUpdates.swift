import Foundation
import Combine
import Shared

/// Routes a plain text delta to the mounted live row before publishing structure.
/// All terminal/tool events still publish in order, including events coalesced by
/// SwiftUI. This owner itself is not observable; only structuralSignal is observed.
@MainActor
final class ChatTimelineUpdates {
    /// Monotonic epoch bumped whenever any part metadata is mutated in place on an existing
    /// `UIMessage`. While unchanged during plain-text streaming deltas, `canUpdateOnlyTail`
    /// skips O(N_loaded × parts) KMP metadata bridging across historical messages in O(1).
    static var partMetadataMutationEpoch: UInt64 {
        ChatPartMetadataEpoch.current()
    }

    static func notePartMetadataMutated() {
        ChatPartMetadataEpoch.bump()
        NativeTimelineToolFactsCache.clearMemoryCache()
    }

    let signals = PassthroughSubject<ChatMessageUpdateSignal, Never>()
    let inlineApprovalRequestIDs = CurrentValueSubject<Set<String>, Never>([])
    let placedDelegatedApprovalIDs = CurrentValueSubject<Set<String>, Never>([])
    let projectionCache = NativeTimelineProjectionCache()
    var hasOlderProvider: (() -> Bool)?
    var loadOlderPageHandler: (() async -> Int)?
    private(set) var structuralMessages: [UIMessage] = []
    private(set) var latestSignal = ChatMessageUpdateSignal()
    private var trackedMessages: [UIMessage] = []
    private weak var trackedSourceState: ChatConversationRunState?
    private var trackedSourceRevision: UInt64?
    private var loadedIdentitiesByObjectID: [ObjectIdentifier: ChatMessageContentIdentity] = [:]
    private var verifiedMetadataEpoch: UInt64 = ChatPartMetadataEpoch.current()
    private var lastTailIdentity: ChatMessageContentIdentity?
    private var lastStructuralTailID: String?
    private var lastStructuralEvent: ChatEvent?
    private var canBypassNextStreamDelta = false
    private var tailHasBodyText = false
    private var consumerOwner: UUID?
    private var consume: ((UIMessage, ChatMessageUpdateSignal) -> Bool)?

    private(set) var onComposerFocus: (() -> Void)?

    func attach(
        owner: UUID,
        onComposerFocus: (() -> Void)? = nil,
        consume: @escaping (UIMessage, ChatMessageUpdateSignal) -> Bool
    ) {
        self.onComposerFocus = onComposerFocus
        consumerOwner = owner
        self.consume = consume
    }

    func detach(owner: UUID) {
        guard consumerOwner == owner else { return }
        setInlineApprovalRequestIDs([], owner: owner)
        setPlacedDelegatedApprovalIDs([], owner: owner)
        consumerOwner = nil
        consume = nil
        onComposerFocus = nil
    }

    func setPlacedDelegatedApprovalIDs(_ ids: Set<String>, owner: UUID) {
        guard consumerOwner == owner, placedDelegatedApprovalIDs.value != ids else { return }
        placedDelegatedApprovalIDs.send(ids)
    }

    func setInlineApprovalRequestIDs(_ ids: Set<String>, owner: UUID) {
        guard consumerOwner == owner, inlineApprovalRequestIDs.value != ids else { return }
        inlineApprovalRequestIDs.send(ids)
    }

    /// True means the caller must publish its structural signal. Raw signal
    /// consumers keep receiving every event even when the timeline stays quiet.
    @discardableResult
    func publish(
        _ signal: ChatMessageUpdateSignal,
        messages: [UIMessage],
        sourceState: ChatConversationRunState? = nil
    ) -> Bool {
        #if DEBUG
        if ChatRenderProbe.enabled {
            ChatRenderProbe.record("timeline-publish:\(signal.event)")
        }
        #endif
        let previousProvisionalTail: UIMessage?
        if let sourceState, sourceState === trackedSourceState,
           let trackedSourceRevision, sourceState.messagesMutationRevision == trackedSourceRevision &+ 1 {
            previousProvisionalTail = sourceState.replacedProvisionalTail
        } else {
            previousProvisionalTail = nil
        }
        trackedSourceState = sourceState
        trackedSourceRevision = sourceState?.messagesMutationRevision
        latestSignal = signal
        defer { signals.send(signal) }
        if signal.event == .assistantStreamDelta {
            guard let tail = messages.last else {
                projectionCache.prepareDisplayTexts(messages: messages)
                ChatRenderProbe.record("tail-fastpath:fail-no-tail")
                structuralMessages = messages
                trackedMessages = []
                loadedIdentitiesByObjectID.removeAll(keepingCapacity: true)
                lastTailIdentity = nil
                canBypassNextStreamDelta = false
                tailHasBodyText = false
                return true
            }
            guard canBypassNextStreamDelta, let previousTailIdentity = lastTailIdentity else {
                projectionCache.prepareDisplayTexts(messages: messages)
                ChatRenderProbe.record("tail-fastpath:fail-no-prev-identity")
                structuralMessages = messages
                updateTrackedIdentities(for: messages)
                tailHasBodyText = Self.hasBodyText(parts: tail.parts)
                canBypassNextStreamDelta = Self.canPrepareStreamBypass(for: tail)
                lastTailIdentity = canBypassNextStreamDelta ? loadedIdentitiesByObjectID[ObjectIdentifier(tail)] : nil
                return true
            }
            if let tailParts = canUpdateOnlyTail(
                messages, previousTailIdentity: previousTailIdentity, replacedProvisionalTail: previousProvisionalTail
            ) {
                let nextTailIdentity = ChatMessageContentIdentity(
                    tail,
                    index: messages.count - 1,
                    bridgedParts: tailParts,
                    reusingFrom: previousTailIdentity,
                    knownMessageId: previousTailIdentity.messageId
                )
                ChatPreparedMessageIdentityCache.shared.evict(objectID: previousTailIdentity.messageObjectID)
                ChatPreparedMessageIdentityCache.shared.store(nextTailIdentity)
                // The identity check above also validates history and mutable metadata.
                // Only this replaced tail needs new display facts before the live consumer runs.
                if let previousTailMessage = previousTailIdentity.message {
                    projectionCache.prepareTailDisplayTexts(
                        tail,
                        replacing: previousTailMessage,
                        identity: nextTailIdentity
                    )
                }
                if consume?(tail, signal) == true {
                    trackedMessages[trackedMessages.count - 1] = tail
                    loadedIdentitiesByObjectID.removeValue(forKey: previousTailIdentity.messageObjectID)
                    loadedIdentitiesByObjectID[ObjectIdentifier(tail)] = nextTailIdentity
                    lastTailIdentity = nextTailIdentity
                    return false
                }
            } else {
                projectionCache.prepareDisplayTexts(messages: messages)
            }
            structuralMessages = messages
            updateTrackedIdentities(for: messages)
            let latestTailParts = loadedIdentitiesByObjectID[ObjectIdentifier(tail)]?.cachedParts ?? tail.parts
            tailHasBodyText = Self.hasBodyText(parts: latestTailParts)
            canBypassNextStreamDelta = Self.canPrepareStreamBypass(for: tail, parts: latestTailParts)
            lastTailIdentity = canBypassNextStreamDelta ? loadedIdentitiesByObjectID[ObjectIdentifier(tail)] : nil
            lastStructuralTailID = ChatMessageProjector.messageId(for: tail)
            lastStructuralEvent = signal.event
            return true
        }
        if (signal.event == .toolResultAppended || signal.event == .toolCallStarted),
           tryBypassNonStructuralToolUpdate(messages: messages) {
            return false
        }
        let resetsWindow: Bool
        switch signal.event {
        case .conversationLoaded, .conversationSwitched, .branchChanged:
            resetsWindow = true
            ChatPreparedMessageIdentityCache.shared.removeAll()
            IOSToolImageRequestBudget.clearMemoryCache()
            projectionCache.prepareDisplayTextsForWindowReset(
                messages: messages,
                windowSize: NativeChatTimelineView.initialViewportPageSize
            )
        case .historyPrepended:
            resetsWindow = false
            projectionCache.prependHistory(
                messages: messages,
                prependedCount: signal.prependedCount,
                sourceRevision: signal.revision
            )
        default:
            resetsWindow = false
            projectionCache.prepareDisplayTexts(messages: messages)
        }
        structuralMessages = messages
        let tail = messages.last
        let resolvedTailIdentity = tail.flatMap {
            projectionCache.preparedIdentity(for: $0, trustingMetadataEpoch: true)
        }
        let resolvedTailParts = resolvedTailIdentity?.cachedParts ?? tail?.parts
        lastStructuralTailID = tail.map { resolvedTailIdentity?.messageId ?? ChatMessageProjector.messageId(for: $0) }
        lastStructuralEvent = signal.event
        if let tail,
           let tailParts = resolvedTailParts,
           Self.canPrepareStreamBypass(for: tail, parts: tailParts) {
            updateTrackedIdentities(for: messages, resetsWindow: resetsWindow)
            tailHasBodyText = Self.hasBodyText(parts: tailParts)
            canBypassNextStreamDelta = true
            lastTailIdentity = loadedIdentitiesByObjectID[ObjectIdentifier(tail)]
        } else {
            trackedMessages = messages
            loadedIdentitiesByObjectID.removeAll(keepingCapacity: true)
            verifiedMetadataEpoch = Self.partMetadataMutationEpoch
            lastTailIdentity = nil
            tailHasBodyText = resolvedTailParts.map { Self.hasBodyText(parts: $0) } ?? false
            canBypassNextStreamDelta = false
        }
        return true
    }

    /// O(1) bypass for tool updates that leave the structural timeline visually identical:
    /// 1. Pure status-only assistant tool updates (`isGlobalStatusOnly == true` before and after,
    ///    zero media/text/phone/screenshot/card/approval-pending changes) — live status is driven
    ///    by the activity channel (`signals.send`), so the timeline skips full projection.
    /// 2. Composing assistant tail tool-output updates whose visible text & `displayTexts` are
    ///    unchanged and all non-media/non-phone/non-screenshot tool metadata/identities match
    ///    (exact `ChatTimelineChunkView.sameVisibleToolTurn` invariant lifted ahead of SwiftUI).
    private func tryBypassNonStructuralToolUpdate(messages: [UIMessage]) -> Bool {
        guard consumerOwner != nil,
              !messages.isEmpty,
              trackedMessages.count == messages.count,
              structuralMessages.count == messages.count,
              verifiedMetadataEpoch == Self.partMetadataMutationEpoch else {
            return false
        }

        // Single-pass pointer scan: require exactly one replaced message.
        var changedIndex: Int?
        let exactSingleChange = trackedMessages.withUnsafeBufferPointer { oldBuf in
            messages.withUnsafeBufferPointer { newBuf in
                for idx in 0 ..< oldBuf.count where oldBuf[idx] !== newBuf[idx] {
                    if changedIndex != nil { return false }
                    changedIndex = idx
                }
                return changedIndex != nil
            }
        }
        guard exactSingleChange, let index = changedIndex else { return false }

        let previous = trackedMessages[index]
        let current = messages[index]
        guard previous.role == MessageRole.assistant,
              current.role == MessageRole.assistant,
              previous.finishedAt == nil,
              current.finishedAt == nil,
              previous.annotations.isEmpty,
              current.annotations.isEmpty else {
            return false
        }
        guard previous.id == current.id else { return false }

        guard let previousFacts = projectionCache.existingPreparedFacts(
            for: previous,
            trustingMetadataEpoch: true
        ) else {
            return false
        }
        let currentID = previousFacts.messageId

        // Reject if either snapshot involves cards, phone groups, or automation screenshot batches.
        guard previousFacts.isVisibleInTimeline,
              previousFacts.phoneMembership == .breaking,
              previousFacts.voiceCallCard == nil,
              previousFacts.crossDeviceCard == nil,
              previousFacts.executionCard == nil,
              previousFacts.botRelayCard == nil else {
            return false
        }
        if case .screenshots = previousFacts.automationScreenshotMembership {
            return false
        }

        let currentParts = current.parts
        let nextIdentity = ChatMessageContentIdentity(
            current,
            index: index,
            bridgedParts: currentParts,
            reusingFrom: previousFacts.identity,
            knownMessageId: currentID
        )
        let nextDisplayTexts = IOSSubAgentOutputProjection.displayTexts(
            in: current,
            cachedParts: currentParts,
            hasTopLevelTextMetadata: nextIdentity.hasNonNilTopLevelTextMetadata
        )
        let nextFacts = NativeTimelineMessageFacts(
            message: current,
            identity: nextIdentity,
            displayTexts: nextDisplayTexts,
            reusingFrom: previousFacts,
            computePartTokens: false
        )

        guard nextFacts.isVisibleInTimeline,
              nextFacts.assistantSource == previousFacts.assistantSource,
              nextFacts.phoneMembership == .breaking,
              nextFacts.voiceCallCard == nil,
              nextFacts.crossDeviceCard == nil,
              nextFacts.executionCard == nil,
              nextFacts.botRelayCard == nil,
              nextFacts.contentObservesGenerationState == previousFacts.contentObservesGenerationState else {
            return false
        }
        if case .screenshots = nextFacts.automationScreenshotMembership {
            return false
        }
        guard previousFacts.automationScreenshotMembership.isBreaking
            == nextFacts.automationScreenshotMembership.isBreaking else {
            return false
        }

        let canBypass: Bool
        if previousFacts.isGlobalStatusOnly && nextFacts.isGlobalStatusOnly {
            // Predicate A: Pure status-only tool update (0-height anchor before & after).
            // Never hide a changed anchor, a new approval request, or a replacement
            // phone/screenshot tool just because both messages happen to be zero-height.
            canBypass = previousFacts.turnToolParts.elementsEqual(nextFacts.turnToolParts) { lhs, rhs in
                if lhs === rhs { return true }
                let before = NativeTimelineToolFactsCache.facts(for: lhs)
                let after = NativeTimelineToolFactsCache.facts(for: rhs)
                return before.toolCallId == after.toolCallId && before.toolName == after.toolName &&
                    !before.isPendingApproval && !after.isPendingApproval &&
                    !before.isPhoneTool && !after.isPhoneTool &&
                    !before.isAutomationScreenshotTool && !after.isAutomationScreenshotTool &&
                    before.approvalAndMetadataSignature == after.approvalAndMetadataSignature
            }
        } else if index == messages.count - 1,
                  !previousFacts.isGlobalStatusOnly,
                  !nextFacts.isGlobalStatusOnly,
                  lastStructuralTailID == currentID,
                  (lastStructuralEvent == .toolCallStarted ||
                   lastStructuralEvent == .toolResultAppended ||
                   lastStructuralEvent == .assistantStreamDelta),
                  previousFacts.trailingTurnSignal == .replyText,
                  nextFacts.trailingTurnSignal == .replyText,
                  !nextFacts.displayTexts.isEmpty,
                  previousFacts.displayTexts == nextFacts.displayTexts,
                  previousFacts.parts.count == nextFacts.parts.count {
            // Predicate B: Composing assistant tail where visible prose is identical and
            // only non-media/non-phone/non-screenshot tool payloads updated in place.
            canBypass = zip(previousFacts.parts, nextFacts.parts).allSatisfy { left, right in
                if left === right { return true }
                switch (left, right) {
                case let (x as UIMessagePart.Text, y as UIMessagePart.Text):
                    return x.metadata == nil && y.metadata == nil && x.text == y.text
                case let (x as UIMessagePart.Tool, y as UIMessagePart.Tool):
                    let first = NativeTimelineToolFactsCache.facts(for: x)
                    let last = NativeTimelineToolFactsCache.facts(for: y)
                    return !first.isMediaBearing && !last.isMediaBearing &&
                        !first.isPhoneTool && !last.isPhoneTool &&
                        !first.isAutomationScreenshotTool && !last.isAutomationScreenshotTool &&
                        first.toolCallId == last.toolCallId &&
                        first.toolName == last.toolName &&
                        first.outputIsEmpty == last.outputIsEmpty &&
                        first.approvalAndMetadataSignature == last.approvalAndMetadataSignature
                default:
                    return false
                }
            }
        } else {
            canBypass = false
        }

        guard canBypass else { return false }

        // A later environment/viewport refresh must read the same receipt as the activity channel.
        structuralMessages[index] = current
        projectionCache.replacePreparedFacts(
            nextFacts,
            replacing: previous,
            at: index,
            in: messages
        )
        trackedMessages[index] = current
        loadedIdentitiesByObjectID.removeValue(forKey: previousFacts.identity.messageObjectID)
        loadedIdentitiesByObjectID[nextIdentity.messageObjectID] = nextIdentity
        if index == messages.count - 1 {
            tailHasBodyText = Self.hasBodyText(parts: currentParts)
            canBypassNextStreamDelta = Self.canPrepareStreamBypass(for: current, parts: currentParts)
            lastTailIdentity = canBypassNextStreamDelta ? nextIdentity : nil
        }
        #if DEBUG
        ChatRenderProbe.record("tool-status-fastpath:hit")
        #endif
        return true
    }

    private static func canPrepareStreamBypass(for tail: UIMessage, parts: [UIMessagePart]? = nil) -> Bool {
        guard tail.role == MessageRole.assistant, tail.finishedAt == nil else { return false }
        let resolvedParts = parts ?? tail.parts
        return resolvedParts.contains { $0 is UIMessagePart.Text || $0 is UIMessagePart.Reasoning }
    }

    private func metadataCheckStartIndex(for count: Int) -> Int {
        let upper = max(0, count - 1)
        guard let cachedStart = projectionCache.cachedLoadedStartIndex else {
            return max(0, count - NativeChatTimelineView.initialViewportPageSize)
        }
        return min(max(0, cachedStart), upper)
    }

    private func updateTrackedIdentities(for messages: [UIMessage], resetsWindow: Bool = false) {
        let currentEpoch = Self.partMetadataMutationEpoch
        let metadataCheckStart = resetsWindow
            ? max(0, messages.count - NativeChatTimelineView.initialViewportPageSize)
            : metadataCheckStartIndex(for: messages.count)
        let epochUnchanged = verifiedMetadataEpoch == currentEpoch
        var nextLoaded: [ObjectIdentifier: ChatMessageContentIdentity] = [:]
        nextLoaded.reserveCapacity(max(0, messages.count - metadataCheckStart))
        for index in metadataCheckStart ..< messages.count {
            let message = messages[index]
            let key = ObjectIdentifier(message)
            if let existing = loadedIdentitiesByObjectID[key],
               epochUnchanged || existing.matches(message) {
                nextLoaded[key] = existing
                ChatPreparedMessageIdentityCache.shared.store(existing)
            } else if let prepared = projectionCache.preparedIdentity(for: message) {
                nextLoaded[key] = prepared
                ChatPreparedMessageIdentityCache.shared.store(prepared)
            } else {
                let built = ChatMessageContentIdentity(message, index: index)
                nextLoaded[key] = built
                ChatPreparedMessageIdentityCache.shared.store(built)
            }
        }
        trackedMessages = messages
        loadedIdentitiesByObjectID = nextLoaded
        verifiedMetadataEpoch = currentEpoch
    }

    /// Returns the single bridged `[UIMessagePart]` array of the updated tail message when the
    /// O(1) live-tail fast path applies, or `nil` when a structural publication is required.
    private func canUpdateOnlyTail(
        _ messages: [UIMessage],
        previousTailIdentity: ChatMessageContentIdentity,
        replacedProvisionalTail: UIMessage?
    ) -> [UIMessagePart]? {
        guard let previous = previousTailIdentity.message else {
            ChatRenderProbe.record("tail-fastpath:fail-released-prev")
            return nil
        }
        guard trackedMessages.count == messages.count else {
            ChatRenderProbe.record("tail-fastpath:fail-count")
            return nil
        }
        guard let current = messages.last else {
            ChatRenderProbe.record("tail-fastpath:fail-no-current")
            return nil
        }
        guard previous.id == current.id else {
            ChatRenderProbe.record("tail-fastpath:fail-id")
            return nil
        }
        guard current.role == .assistant else {
            ChatRenderProbe.record("tail-fastpath:fail-role")
            return nil
        }
        guard (previous.finishedAt == nil) == (current.finishedAt == nil) else {
            ChatRenderProbe.record("tail-fastpath:fail-finishedAt")
            return nil
        }
        let previousParts = previousTailIdentity.cachedParts
        let currentParts = current.parts
        guard previousParts.count == currentParts.count else {
            ChatRenderProbe.record("tail-fastpath:fail-parts-count")
            return nil
        }
        guard previous.annotations == current.annotations else {
            ChatRenderProbe.record("tail-fastpath:fail-annotations")
            return nil
        }
        guard previous.modelId == current.modelId, previous.translation == current.translation else {
            ChatRenderProbe.record("tail-fastpath:fail-model-or-translation")
            return nil
        }
        guard tailHasBodyText == Self.hasBodyText(parts: currentParts) else {
            ChatRenderProbe.record("tail-fastpath:fail-tailHasBodyText")
            return nil
        }
        guard previousTailIdentity.hasSameMetadata(as: currentParts) else {
            ChatRenderProbe.record("tail-fastpath:fail-metadata")
            return nil
        }
        let historyCount = max(0, messages.count - 1)
        if replacedProvisionalTail === previous {
            ChatRenderProbe.record("tail-fastpath:verified-tail-mutation")
        } else {
            let prefixMatched = trackedMessages.withUnsafeBufferPointer { srcBuf in
                messages.withUnsafeBufferPointer { msgBuf in
                    for index in 0..<historyCount {
                        if srcBuf[index] !== msgBuf[index] {
                            return false
                        }
                    }
                    return true
                }
            }
            guard prefixMatched else {
                ChatRenderProbe.record("tail-fastpath:fail-history-match")
                return nil
            }
        }
        if verifiedMetadataEpoch != Self.partMetadataMutationEpoch {
            let metadataCheckStart = metadataCheckStartIndex(for: messages.count)
            for index in metadataCheckStart..<historyCount {
                let message = messages[index]
                guard let identity = loadedIdentitiesByObjectID[ObjectIdentifier(message)],
                      identity.matches(message) else {
                    ChatRenderProbe.record("tail-fastpath:fail-history-match")
                    return nil
                }
            }
            verifiedMetadataEpoch = Self.partMetadataMutationEpoch
        }
        let partsMatch = zip(previousParts, currentParts).allSatisfy { old, new in
            if old is UIMessagePart.Text, new is UIMessagePart.Text { return true }
            if let old = old as? UIMessagePart.Reasoning, let new = new as? UIMessagePart.Reasoning {
                return (old.finishedAt == nil) == (new.finishedAt == nil)
            }
            return old === new
        }
        guard partsMatch else {
            ChatRenderProbe.record("tail-fastpath:fail-parts-identity")
            return nil
        }
        ChatRenderProbe.record("tail-fastpath:hit")
        return currentParts
    }

    private static func hasBodyText(parts: [UIMessagePart]) -> Bool {
        parts.contains { ($0 as? UIMessagePart.Text)?.text.contains { !$0.isWhitespace } == true }
    }
}
