import SwiftUI
import UIKit
import Shared
import ChatLayout
import Combine

@MainActor
final class NativeTimelineProjectionCache {
    private var cachedProjection: NativeTimelineProjection?
    private var cachedChunks: [NativeTimelineChunk]?
    private var previousReusableChunks: [NativeTimelineChunk]?
    private var cachedChunksProjectionToken: String?
    private var structuralKey: Int?
    private var cachedBaseConfigKey: Int?
    private var cachedPrependConfigKey: Int?
    let settings = NativeTimelineSettingsCache()
    private var messageCount = 0
    var cachedMessageCount: Int { messageCount }
    private var lastMessageID: String?
    private var sourceRevision: Int?
    private var renderRevision: UInt64 = 0
    private var startIndex = 0
    var cachedLoadedStartIndex: Int? {
        cachedProjection != nil ? startIndex : nil
    }
    private(set) var chunkOriginOffset = 0
    private var lastPrependedRevision: Int?
    private var pendingPrependCount = 0
    private var sourceMessages: [UIMessage] = []
    private var preparedMessagesSnapshot: [UIMessage] = []
    private var preparedWindowStart = 0
    private var orderedFacts: [NativeTimelineMessageFacts?] = []
    private var factsByObjectID: [ObjectIdentifier: NativeTimelineMessageFacts] = [:]
    private var indexedMessagesSnapshot: [UIMessage] = []
    private var messageIndexByID: [String: Int] = [:]
    private var compactBoundaries: [ChatContextCompactBoundary] = []
    private var liveTaskTailIDs: Set<String> = []
    private var cachedStreamedMessageIDs: Set<String> = []
    private var cachedEvent: ChatEvent?
    private var cachedIsGenerationActive = false
    private(set) var lastResetRevision: Int?

    /// Cold start / conversation switch / branch reset: only prepare the initial viewport
    /// window + active tail instead of synchronously traversing the entire history.
    func prepareDisplayTextsForWindowReset(
        messages: [UIMessage],
        windowSize: Int = NativeChatTimelineView.historyPageSize
    ) {
        chunkOriginOffset = 0
        lastPrependedRevision = nil
        pendingPrependCount = 0
        let initialWindowStart = max(0, messages.count - max(1, windowSize))
        rebuildPreparedDisplayTexts(messages: messages, from: initialWindowStart)
    }

    /// Incrementally handles SQLite cursor history prepend:
    /// shifts `chunkOriginOffset -= prependedCount` so existing chunks keep invariant IDs,
    /// preserves existing `factsByObjectID`, `displayTexts`, `cachedProjection`, and
    /// `previousReusableChunks`, and prepares facts only for the newly revealed prefix
    /// `[max(0, prependedCount - historyPageSize), prependedCount)`.
    func prependHistory(
        messages: [UIMessage],
        prependedCount: Int,
        sourceRevision: Int? = nil
    ) {
        if let sourceRevision, lastPrependedRevision == sourceRevision {
            return
        }
        let revealedStart = max(0, min(messages.count, prependedCount - NativeChatTimelineView.historyPageSize))
        guard prependedCount > 0, prependedCount <= messages.count else {
            reset(forRevision: nil, preservingPreparedFacts: false)
            rebuildPreparedDisplayTexts(messages: messages, from: revealedStart)
            lastPrependedRevision = sourceRevision
            return
        }

        let baseline = !sourceMessages.isEmpty ? sourceMessages : preparedMessagesSnapshot
        let canIncrementallyPrepend: Bool = {
            guard !baseline.isEmpty, messages.count == baseline.count + prependedCount else {
                return false
            }
            return baseline.withUnsafeBufferPointer { oldBuf in
                messages.withUnsafeBufferPointer { newBuf in
                    for index in 0 ..< oldBuf.count {
                        if oldBuf[index] !== newBuf[prependedCount + index] { return false }
                    }
                    return true
                }
            }
        }()

        guard canIncrementallyPrepend else {
            reset(forRevision: nil, preservingPreparedFacts: false)
            rebuildPreparedDisplayTexts(messages: messages, from: revealedStart)
            lastPrependedRevision = sourceRevision
            return
        }

        chunkOriginOffset -= prependedCount
        for index in revealedStart ..< prependedCount {
            let message = messages[index]
            let key = ObjectIdentifier(message)
            if let cached = factsByObjectID[key],
               cached.hasPreparedDisplayTexts,
               cached.identity.matches(message) {
                ChatPreparedMessageIdentityCache.shared.store(cached.identity)
                continue
            }
            ChatRenderProbe.record("display-facts:visit")
            let identity = ChatMessageContentIdentity(message, index: index)
            ChatPreparedMessageIdentityCache.shared.store(identity)
            factsByObjectID[key] = NativeTimelineMessageFacts(
                message: message,
                identity: identity,
                displayTexts: IOSSubAgentOutputProjection.displayTexts(in: message, cachedParts: identity.cachedParts)
            )
        }
        preparedWindowStart = revealedStart
        preparedMessagesSnapshot = messages
        if let existingChunks = cachedChunks {
            previousReusableChunks = existingChunks
        }
        cachedChunks = nil
        cachedChunksProjectionToken = nil
        indexedMessagesSnapshot = []
        messageIndexByID.removeAll(keepingCapacity: true)
        if !sourceMessages.isEmpty {
            pendingPrependCount += prependedCount
        }
        lastPrependedRevision = sourceRevision
    }

    private func rebuildPreparedDisplayTexts(messages: [UIMessage], from start: Int) {
        var prepared: [ObjectIdentifier: NativeTimelineMessageFacts] = [:]
        prepared.reserveCapacity(messages.count - start)
        for index in start ..< messages.count {
            let message = messages[index]
            let key = ObjectIdentifier(message)
            if let cached = factsByObjectID[key],
               cached.hasPreparedDisplayTexts,
               cached.identity.matches(message) {
                prepared[key] = cached
                ChatPreparedMessageIdentityCache.shared.store(cached.identity)
            } else {
                ChatRenderProbe.record("display-facts:visit")
                let identity = ChatMessageContentIdentity(message, index: index)
                ChatPreparedMessageIdentityCache.shared.store(identity)
                prepared[key] = NativeTimelineMessageFacts(
                    message: message,
                    identity: identity,
                    displayTexts: IOSSubAgentOutputProjection.displayTexts(in: message, cachedParts: identity.cachedParts)
                )
            }
        }
        factsByObjectID = prepared
        preparedWindowStart = start
        preparedMessagesSnapshot = messages
    }

    /// History paging / anchor jump path: prepare display texts only for the newly revealed
    /// slice `[lowerBound, upperBound)` before the timeline mounts those rows.
    func prepareDisplayTexts(messages: [UIMessage], from lowerBound: Int, through upperBound: Int) {
        let clampedLower = max(0, min(lowerBound, messages.count))
        let clampedUpper = max(clampedLower, min(upperBound, messages.count))
        guard clampedLower < clampedUpper else { return }
        for index in clampedLower ..< clampedUpper {
            let message = messages[index]
            let key = ObjectIdentifier(message)
            if let cached = factsByObjectID[key],
               cached.hasPreparedDisplayTexts,
               cached.identity.matches(message) {
                ChatPreparedMessageIdentityCache.shared.store(cached.identity)
                continue
            }
            ChatRenderProbe.record("display-facts:visit")
            let identity = ChatMessageContentIdentity(message, index: index)
            ChatPreparedMessageIdentityCache.shared.store(identity)
            factsByObjectID[key] = NativeTimelineMessageFacts(
                message: message,
                identity: identity,
                displayTexts: IOSSubAgentOutputProjection.displayTexts(
                    in: message,
                    cachedParts: identity.cachedParts,
                    hasTopLevelTextMetadata: identity.hasNonNilTopLevelTextMetadata
                )
            )
        }
        preparedWindowStart = min(preparedWindowStart, clampedLower)
        preparedMessagesSnapshot = messages
    }

    /// Installs facts precomputed on a background task (e.g. progressive 12 -> 60 backfill)
    /// without blocking the main thread on KMP bridging or sub-agent envelope decoding.
    func installPrewarmedFacts(
        _ prewarmed: [(ObjectIdentifier, NativeTimelineMessageFacts)],
        messages: [UIMessage],
        windowStart: Int
    ) {
        for (key, facts) in prewarmed {
            if let existing = factsByObjectID[key], existing.hasPreparedDisplayTexts {
                continue
            }
            factsByObjectID[key] = facts
            ChatPreparedMessageIdentityCache.shared.store(facts.identity)
        }
        preparedWindowStart = min(preparedWindowStart, max(0, windowStart))
        if preparedMessagesSnapshot.count == messages.count {
            preparedMessagesSnapshot = messages
        }
    }

    func createdAtDate(for message: UIMessage) -> Date? {
        if let cached = factsByObjectID[ObjectIdentifier(message)] {
            return cached.createdAtDate
        }
        return ChatContextSnapshot.date(from: message.createdAt)
    }

    /// Lightweight ID-only lookup for history positioning and quote navigation.
    /// Does not decode display texts, bridge message parts, or construct full facts.
    func messageIndex(for messageID: String, in messages: [UIMessage]) -> Int? {
        ensureLightweightIDIndex(for: messages)
        return messageIndexByID[messageID]
    }

    func availableMessageIDs(in messages: [UIMessage]) -> Set<String> {
        ensureLightweightIDIndex(for: messages)
        return Set(messageIndexByID.keys)
    }

    private func ensureLightweightIDIndex(for messages: [UIMessage]) {
        if indexedMessagesSnapshot.count == messages.count {
            let identical = indexedMessagesSnapshot.withUnsafeBufferPointer { oldBuf in
                messages.withUnsafeBufferPointer { newBuf in
                    for index in 0 ..< messages.count {
                        if oldBuf[index] !== newBuf[index] { return false }
                    }
                    return true
                }
            }
            if identical { return }
            // Fast path: only tail or a few messages replaced with same count.
            var allSameIDs = true
            for index in 0 ..< messages.count where indexedMessagesSnapshot[index] !== messages[index] {
                let oldID = ChatMessageProjector.messageId(for: indexedMessagesSnapshot[index])
                let newID = ChatMessageProjector.messageId(for: messages[index])
                if oldID != newID {
                    allSameIDs = false
                    break
                }
            }
            if allSameIDs {
                indexedMessagesSnapshot = messages
                return
            }
        } else if !indexedMessagesSnapshot.isEmpty, messages.count > indexedMessagesSnapshot.count {
            let sharedCount = indexedMessagesSnapshot.count
            let prefixIdentical = indexedMessagesSnapshot.withUnsafeBufferPointer { oldBuf in
                messages.withUnsafeBufferPointer { newBuf in
                    for index in 0 ..< sharedCount {
                        if oldBuf[index] !== newBuf[index] { return false }
                    }
                    return true
                }
            }
            if prefixIdentical {
                for index in sharedCount ..< messages.count {
                    let id = factsByObjectID[ObjectIdentifier(messages[index])]?.messageId
                        ?? ChatMessageProjector.messageId(for: messages[index])
                    messageIndexByID[id] = index
                }
                indexedMessagesSnapshot = messages
                return
            }
        }
        var next: [String: Int] = [:]
        next.reserveCapacity(messages.count)
        for (index, message) in messages.enumerated() {
            let id = factsByObjectID[ObjectIdentifier(message)]?.messageId
                ?? ChatMessageProjector.messageId(for: message)
            next[id] = index
        }
        messageIndexByID = next
        indexedMessagesSnapshot = messages
    }

    /// Called by the message-event owner, before publishing any render signal.
    /// Reuse the existing facts/identity cache; body-side projection only reads prepared text.
    func prepareDisplayTexts(messages: [UIMessage]) {
        let initialWindowStart = max(0, messages.count - NativeChatTimelineView.historyPageSize)
        let baseline = preparedMessagesSnapshot.isEmpty ? sourceMessages : preparedMessagesSnapshot
        if baseline.isEmpty {
            prepareDisplayTextsForWindowReset(messages: messages)
            return
        }
        let loadedStart = min(cachedLoadedStartIndex ?? initialWindowStart, initialWindowStart, preparedWindowStart)
        if messages.count == baseline.count || messages.count == baseline.count + 1 {
            let sharedCount = baseline.count
            var allUnchanged = messages.count == sharedCount
            for index in 0 ..< sharedCount {
                let message = messages[index]
                if baseline[index] === message {
                    if index < loadedStart { continue }
                    let key = ObjectIdentifier(message)
                    if let cached = factsByObjectID[key],
                       cached.hasPreparedDisplayTexts,
                       cached.identity.matches(message) {
                        ChatPreparedMessageIdentityCache.shared.store(cached.identity)
                        continue
                    }
                }
                allUnchanged = false
                ChatRenderProbe.record("display-facts:visit")
                let previousFacts = factsByObjectID.removeValue(forKey: ObjectIdentifier(baseline[index]))
                let key = ObjectIdentifier(message)
                let identity = ChatMessageContentIdentity(
                    message,
                    index: index,
                    reusingFrom: previousFacts?.identity
                )
                ChatPreparedMessageIdentityCache.shared.store(identity)
                factsByObjectID[key] = NativeTimelineMessageFacts(
                    message: message,
                    identity: identity,
                    displayTexts: IOSSubAgentOutputProjection.displayTexts(
                        in: message,
                        cachedParts: identity.cachedParts,
                        hasTopLevelTextMetadata: identity.hasNonNilTopLevelTextMetadata
                    ),
                    reusingFrom: previousFacts
                )
            }
            if messages.count == sharedCount + 1 {
                let index = sharedCount
                let message = messages[index]
                let key = ObjectIdentifier(message)
                if let cached = factsByObjectID[key],
                   cached.hasPreparedDisplayTexts,
                   cached.identity.matches(message) {
                    ChatPreparedMessageIdentityCache.shared.store(cached.identity)
                } else {
                    ChatRenderProbe.record("display-facts:visit")
                    let identity = ChatMessageContentIdentity(message, index: index)
                    ChatPreparedMessageIdentityCache.shared.store(identity)
                    factsByObjectID[key] = NativeTimelineMessageFacts(
                        message: message,
                        identity: identity,
                        displayTexts: IOSSubAgentOutputProjection.displayTexts(
                            in: message,
                            cachedParts: identity.cachedParts,
                            hasTopLevelTextMetadata: identity.hasNonNilTopLevelTextMetadata
                        )
                    )
                }
            }
            preparedMessagesSnapshot = messages
            if allUnchanged || factsByObjectID.count <= max(messages.count - loadedStart, 0) + 64 {
                return
            }
        }
        rebuildPreparedDisplayTexts(messages: messages, from: loadedStart)
    }

    func chunks(for projection: NativeTimelineProjection) -> [NativeTimelineChunk] {
        if let cachedChunks,
           cachedChunksProjectionToken == projection.latestRenderToken,
           let cachedProjection,
           cachedProjection.entries.count == projection.entries.count {
            return cachedChunks
        }
        let grouped = NativeTimelineChunk.group(
            projection.entries,
            reusing: cachedChunks ?? previousReusableChunks,
            originOffset: chunkOriginOffset
        )
        cachedChunks = grouped
        previousReusableChunks = grouped
        cachedChunksProjectionToken = projection.latestRenderToken
        return grouped
    }

    func preparedIdentity(
        for message: UIMessage,
        trustingMetadataEpoch: Bool = false
    ) -> ChatMessageContentIdentity? {
        guard let cached = factsByObjectID[ObjectIdentifier(message)],
              cached.identity.matches(message, trustingMetadataEpoch: trustingMetadataEpoch) else { return nil }
        return cached.identity
    }

    func existingPreparedFacts(
        for message: UIMessage,
        trustingMetadataEpoch: Bool = false
    ) -> NativeTimelineMessageFacts? {
        guard let cached = factsByObjectID[ObjectIdentifier(message)],
              cached.hasPreparedDisplayTexts,
              cached.identity.matches(message, trustingMetadataEpoch: trustingMetadataEpoch) else { return nil }
        return cached
    }

    /// O(1) incremental fact replacement used by the status-only / non-visual tool update bypass.
    func replacePreparedFacts(
        _ nextFacts: NativeTimelineMessageFacts,
        replacing previous: UIMessage,
        at index: Int,
        in messages: [UIMessage]
    ) {
        let previousKey = ObjectIdentifier(previous)
        factsByObjectID.removeValue(forKey: previousKey)
        ChatPreparedMessageIdentityCache.shared.evict(objectID: previousKey)
        factsByObjectID[nextFacts.identity.messageObjectID] = nextFacts
        ChatPreparedMessageIdentityCache.shared.store(nextFacts.identity)
        if preparedMessagesSnapshot.count == messages.count,
           index < preparedMessagesSnapshot.count,
           preparedMessagesSnapshot[index] === previous {
            preparedMessagesSnapshot[index] = messages[index]
        } else {
            preparedMessagesSnapshot = messages
        }
    }

    func prepareTailDisplayTexts(
        _ message: UIMessage,
        replacing previous: UIMessage,
        identity: ChatMessageContentIdentity? = nil
    ) {
        ChatRenderProbe.record("display-facts:visit")
        let previousFacts = factsByObjectID.removeValue(forKey: ObjectIdentifier(previous))
        let resolvedIdentity = identity ?? ChatMessageContentIdentity(
            message,
            reusingFrom: previousFacts?.identity
        )
        ChatPreparedMessageIdentityCache.shared.store(resolvedIdentity)
        factsByObjectID[ObjectIdentifier(message)] = NativeTimelineMessageFacts(
            message: message,
            identity: resolvedIdentity,
            displayTexts: IOSSubAgentOutputProjection.displayTexts(
                in: message,
                cachedParts: resolvedIdentity.cachedParts,
                hasTopLevelTextMetadata: resolvedIdentity.hasNonNilTopLevelTextMetadata
            ),
            reusingFrom: previousFacts
        )
        if !preparedMessagesSnapshot.isEmpty, preparedMessagesSnapshot.last === previous {
            preparedMessagesSnapshot[preparedMessagesSnapshot.count - 1] = message
        }
    }

    func displayTexts(for message: UIMessage) -> [Int: String] {
        guard let facts = factsByObjectID[ObjectIdentifier(message)], facts.identity.matches(message) else {
            return IOSSubAgentOutputProjection.unpreparedDisplayTexts(in: message)
        }
        return facts.displayTexts
    }

    func projection(
        messages: [UIMessage],
        event: ChatEvent,
        sourceRevision: Int,
        startIndex: Int,
        configurationIssue: ChatConfigurationIssue?,
        isGenerationActive: Bool,
        isLoading: Bool,
        isRecognizingImages: Bool,
        contextCompactState: ChatContextCompactState,
        contextCompactBoundaries: [ChatContextCompactBoundary],
        viewportState: ChatViewportState,
        displaySettingSignature: Int,
        generativeUiSettingSignature: Int,
        renderStateRevision: UInt64,
        reasoningLevelLabel: String?,
        streamedMessageIDs: Set<String>,
        liveTaskTailIDs: Set<String> = [],
        renderStateStore: ChatRenderStateStore,
        variantInfoProvider: (Int) -> IOSConversationStore.VariantInfo?,
        expandedPhoneToolGroupIDs: Set<String> = [],
        prependedCount: Int = 0,
        contentHashProvider: (ChatMessageRowModel, Bool) -> Int
    ) -> NativeTimelineProjection {
        if event == .historyPrepended,
           self.sourceRevision != sourceRevision,
           lastPrependedRevision != sourceRevision {
            let effectivePrependedCount = prependedCount > 0
                ? prependedCount
                : max(0, messages.count - sourceMessages.count)
            prependHistory(
                messages: messages,
                prependedCount: effectivePrependedCount,
                sourceRevision: sourceRevision
            )
        }
        let lastID: String? = {
            guard let last = messages.last else { return nil }
            if let cached = factsByObjectID[ObjectIdentifier(last)] {
                return cached.messageId
            }
            return ChatMessageProjector.messageId(for: last)
        }()
        let hasCompactionBoundaries = NativeTimelineProjector.hasCompactionBoundaries(contextCompactBoundaries)
        let key = Self.structuralKey(
            expandedPhoneToolGroupIDs: expandedPhoneToolGroupIDs,
            configurationIssue: configurationIssue,
            isGenerationActive: isGenerationActive,
            isLoading: isLoading,
            isRecognizingImages: isRecognizingImages,
            contextCompactState: contextCompactState,
            contextCompactBoundaries: contextCompactBoundaries,
            displaySettingSignature: displaySettingSignature,
            generativeUiSettingSignature: generativeUiSettingSignature,
            reasoningLevelLabel: reasoningLevelLabel
        )
        let baseConfigKey = Self.baseConfigKey(
            expandedPhoneToolGroupIDs: expandedPhoneToolGroupIDs,
            configurationIssue: configurationIssue,
            isRecognizingImages: isRecognizingImages,
            contextCompactState: contextCompactState,
            contextCompactBoundaries: contextCompactBoundaries,
            viewportFarFromBottom: viewportState.liveRenderingFarFromBottom,
            displaySettingSignature: displaySettingSignature,
            generativeUiSettingSignature: generativeUiSettingSignature,
            renderStateRevision: renderStateRevision,
            reasoningLevelLabel: reasoningLevelLabel,
            startIndex: startIndex,
            liveTaskTailIDs: liveTaskTailIDs,
            renderStateStore: renderStateStore
        )
        let prependConfigKey = Self.prependConfigKey(
            expandedPhoneToolGroupIDs: expandedPhoneToolGroupIDs,
            configurationIssue: configurationIssue,
            isGenerationActive: isGenerationActive,
            isRecognizingImages: isRecognizingImages,
            contextCompactState: contextCompactState,
            viewportFarFromBottom: viewportState.liveRenderingFarFromBottom,
            displaySettingSignature: displaySettingSignature,
            generativeUiSettingSignature: generativeUiSettingSignature,
            renderStateRevision: renderStateRevision,
            reasoningLevelLabel: reasoningLevelLabel,
            liveTaskTailIDs: liveTaskTailIDs,
            renderStateStore: renderStateStore
        )

        let canReuseStructure = key == structuralKey &&
            baseConfigKey == cachedBaseConfigKey &&
            messageCount == messages.count && lastMessageID == lastID &&
            self.startIndex == startIndex && compactBoundaries == contextCompactBoundaries &&
            self.liveTaskTailIDs == liveTaskTailIDs

        if canReuseStructure,
           pendingPrependCount == 0,
           self.sourceRevision == sourceRevision,
           renderRevision == renderStateRevision,
           cachedStreamedMessageIDs == streamedMessageIDs,
           let cachedProjection {
            return cachedProjection
        }

        // Incremental SQLite history prepend fast path:
        // preserve existing projected entries, facts, displayTexts, and chunk IDs;
        // build facts and entries only for the newly revealed prepended prefix.
        if pendingPrependCount > 0,
           let cachedProjection,
           !sourceMessages.isEmpty,
           messages.count == sourceMessages.count + pendingPrependCount,
           prependConfigKey == cachedPrependConfigKey,
           cachedStreamedMessageIDs == streamedMessageIDs,
           startIndex <= pendingPrependCount + self.startIndex,
           boundariesAllowIncrementalPrepend(
               nextBoundaries: contextCompactBoundaries,
               previousProjection: cachedProjection
           ) {
            let effectivePrependedCount = pendingPrependCount
            let suffixMatches = sourceMessages.withUnsafeBufferPointer { srcBuf in
                messages.withUnsafeBufferPointer { msgBuf in
                    for index in 0 ..< srcBuf.count {
                        if srcBuf[index] !== msgBuf[effectivePrependedCount + index] { return false }
                    }
                    return true
                }
            }
            if suffixMatches {
                let clampedStart = max(0, min(startIndex, messages.count))
                let existingStartInNewMessages = effectivePrependedCount + max(0, self.startIndex)
                var nextOrderedFacts = [NativeTimelineMessageFacts?](repeating: nil, count: messages.count)
                if orderedFacts.count == sourceMessages.count {
                    for index in 0 ..< sourceMessages.count {
                        nextOrderedFacts[effectivePrependedCount + index] = orderedFacts[index]
                    }
                } else {
                    for index in 0 ..< sourceMessages.count {
                        let message = messages[effectivePrependedCount + index]
                        nextOrderedFacts[effectivePrependedCount + index] = factsByObjectID[ObjectIdentifier(message)]
                    }
                }
                for index in clampedStart ..< existingStartInNewMessages {
                    if let existing = nextOrderedFacts[index], existing.identity.matches(messages[index]) {
                        factsByObjectID[ObjectIdentifier(messages[index])] = existing
                        continue
                    }
                    let message = messages[index]
                    let msgKey = ObjectIdentifier(message)
                    let fact = factsByObjectID[msgKey].flatMap { $0.identity.matches(message) ? $0 : nil }
                        ?? NativeTimelineMessageFacts(message: message, index: index)
                    nextOrderedFacts[index] = fact
                    factsByObjectID[msgKey] = fact
                }
                let episodeBoundariesByAnchor = contextCompactBoundaries.isEmpty
                    ? [:]
                    : Dictionary(grouping: contextCompactBoundaries, by: \.afterMessageId)
                if let increment = NativeTimelineProjector.prependingHistory(
                    from: cachedProjection,
                    prependedCount: effectivePrependedCount,
                    previousStartIndex: self.startIndex,
                    startIndex: startIndex,
                    messages: messages,
                    orderedFacts: nextOrderedFacts,
                    factsByObjectID: factsByObjectID,
                    episodeBoundariesByAnchor: episodeBoundariesByAnchor,
                    isGenerationActive: isGenerationActive,
                    viewportState: viewportState,
                    displaySettingSignature: displaySettingSignature,
                    generativeUiSettingSignature: generativeUiSettingSignature,
                    renderStateRevision: renderStateRevision,
                    reasoningLevelLabel: reasoningLevelLabel,
                    streamedMessageIDs: streamedMessageIDs,
                    liveTaskTailIDs: liveTaskTailIDs,
                    renderStateStore: renderStateStore,
                    variantInfoProvider: variantInfoProvider,
                    contentHashProvider: contentHashProvider,
                    expandedPhoneToolGroupIDs: expandedPhoneToolGroupIDs
                ) {
                    #if DEBUG
                    ChatRenderProbe.record("projection:incremental-prepend")
                    #endif
                    self.orderedFacts = nextOrderedFacts
                    recordState(
                        projection: increment,
                        messages: messages,
                        lastID: lastID,
                        structuralKey: key,
                        baseConfigKey: baseConfigKey,
                        prependConfigKey: prependConfigKey,
                        sourceRevision: sourceRevision,
                        renderStateRevision: renderStateRevision,
                        startIndex: startIndex,
                        compactBoundaries: contextCompactBoundaries,
                        liveTaskTailIDs: liveTaskTailIDs,
                        streamedMessageIDs: streamedMessageIDs,
                        event: event,
                        isGenerationActive: isGenerationActive
                    )
                    return increment
                }
            }
        }

        if canReuseStructure,
           event == .assistantStreamDelta,
           let cachedProjection,
           streamingHistoryIsUnchanged(messages: messages),
           let increment = NativeTimelineProjector.replacingStreamingTail(
            in: cachedProjection,
            messages: messages,
            event: event,
            isGenerationActive: isGenerationActive,
            viewportState: viewportState,
            displaySettingSignature: displaySettingSignature,
            generativeUiSettingSignature: generativeUiSettingSignature,
            renderStateRevision: renderStateRevision,
            reasoningLevelLabel: reasoningLevelLabel,
            streamedMessageIDs: streamedMessageIDs,
            renderStateStore: renderStateStore,
            variantInfoProvider: variantInfoProvider,
            contentHashProvider: contentHashProvider,
            expandedPhoneToolGroupIDs: expandedPhoneToolGroupIDs,
            liveTaskTailIDs: liveTaskTailIDs,
            factsByObjectID: factsByObjectID
           ) {
            if let tail = messages.last {
                let tailFacts = factsByObjectID[ObjectIdentifier(tail)] ?? NativeTimelineMessageFacts(message: tail, index: messages.count - 1)
                if orderedFacts.count == messages.count {
                    orderedFacts[messages.count - 1] = tailFacts
                }
                factsByObjectID[ObjectIdentifier(tail)] = tailFacts
            }
            recordState(
                projection: increment,
                messages: messages,
                lastID: lastID,
                structuralKey: key,
                baseConfigKey: baseConfigKey,
                prependConfigKey: prependConfigKey,
                sourceRevision: sourceRevision,
                renderStateRevision: renderStateRevision,
                startIndex: startIndex,
                compactBoundaries: contextCompactBoundaries,
                liveTaskTailIDs: liveTaskTailIDs,
                streamedMessageIDs: streamedMessageIDs,
                event: event,
                isGenerationActive: isGenerationActive
            )
            return increment
        }

        // Fast in-place path for tool updates, historical backfills, structural delta fallbacks,
        // stream close, and generation completion flips inside the loaded window:
        // avoids allocating a 2,000+ element orderedFacts array, 2,000+ entry dictionary,
        // and 2,000+ element unchangedMessageIDs Set when unloaded history is unchanged.
        let canReuseWindowBase = baseConfigKey == cachedBaseConfigKey &&
            messageCount == messages.count && lastMessageID == lastID &&
            self.startIndex == startIndex && compactBoundaries == contextCompactBoundaries &&
            self.liveTaskTailIDs == liveTaskTailIDs
        if canReuseWindowBase,
           renderRevision == renderStateRevision,
           sourceMessages.count == messages.count,
           orderedFacts.count == messages.count,
           let cachedProjection {
            let clampedStart = min(max(0, startIndex), messages.count)
            let unloadedPrefixIdentical = sourceMessages.withUnsafeBufferPointer { srcBuf in
                messages.withUnsafeBufferPointer { msgBuf in
                    for index in 0..<clampedStart {
                        if srcBuf[index] !== msgBuf[index] { return false }
                    }
                    return true
                }
            }
            if unloadedPrefixIdentical {
                var canReplaceLoadedInPlace = true
                var pendingReplacements: [(index: Int, oldFact: NativeTimelineMessageFacts, newFact: NativeTimelineMessageFacts, newMessage: UIMessage)] = []
                var unchangedMessageIDs = Set<String>()
                unchangedMessageIDs.reserveCapacity(max(0, messages.count - clampedStart))
                for index in clampedStart..<messages.count {
                    let message = messages[index]
                    guard let oldFact = orderedFacts[index] else {
                        canReplaceLoadedInPlace = false
                        break
                    }
                    if sourceMessages[index] === message, oldFact.identity.matches(message) {
                        unchangedMessageIDs.insert(oldFact.messageId)
                    } else {
                        let newFact = factsByObjectID[ObjectIdentifier(message)]
                            .flatMap { $0.identity.matches(message) ? $0 : nil }
                            ?? NativeTimelineMessageFacts(message: message, index: index)
                        if oldFact.messageId == newFact.messageId,
                           oldFact.rawRole == MessageRole.assistant,
                           newFact.rawRole == oldFact.rawRole {
                            pendingReplacements.append((index, oldFact, newFact, message))
                        } else {
                            canReplaceLoadedInPlace = false
                            break
                        }
                    }
                }
                if canReplaceLoadedInPlace {
                    for replacement in pendingReplacements {
                        factsByObjectID[ObjectIdentifier(replacement.newMessage)] = replacement.newFact
                        orderedFacts[replacement.index] = replacement.newFact
                    }
                    if let increment = NativeTimelineProjector.replacingToolMessages(
                        in: cachedProjection, messages: messages, event: event, startIndex: startIndex,
                        unchangedMessageIDs: unchangedMessageIDs,
                        isGenerationActive: isGenerationActive,
                        previousIsGenerationActive: cachedIsGenerationActive,
                        viewportState: viewportState,
                        displaySettingSignature: displaySettingSignature,
                        generativeUiSettingSignature: generativeUiSettingSignature,
                        renderStateRevision: renderStateRevision, reasoningLevelLabel: reasoningLevelLabel,
                        streamedMessageIDs: streamedMessageIDs, renderStateStore: renderStateStore,
                        variantInfoProvider: variantInfoProvider, contentHashProvider: contentHashProvider,
                        expandedPhoneToolGroupIDs: expandedPhoneToolGroupIDs,
                        liveTaskTailIDs: liveTaskTailIDs,
                        factsByObjectID: factsByObjectID
                    ) {
                        recordState(
                            projection: increment,
                            messages: messages,
                            lastID: lastID,
                            structuralKey: key,
                            baseConfigKey: baseConfigKey,
                            prependConfigKey: prependConfigKey,
                            sourceRevision: sourceRevision,
                            renderStateRevision: renderStateRevision,
                            startIndex: startIndex,
                            compactBoundaries: contextCompactBoundaries,
                            liveTaskTailIDs: liveTaskTailIDs,
                            streamedMessageIDs: streamedMessageIDs,
                            event: event,
                            isGenerationActive: isGenerationActive
                        )
                        return increment
                    }
                    // Restore orderedFacts if replacingToolMessages declined to reuse.
                    for replacement in pendingReplacements {
                        orderedFacts[replacement.index] = replacement.oldFact
                    }
                }
            }
        }

        // Fast in-place tail append path (user send / new assistant message appended):
        // Episode dividers do not compact history, so keep O(1) tail append active whenever
        // there are no real compaction boundaries and boundary definitions are unchanged.
        if baseConfigKey == cachedBaseConfigKey,
           !hasCompactionBoundaries,
           self.compactBoundaries == contextCompactBoundaries,
           self.startIndex == startIndex,
           !sourceMessages.isEmpty,
           messages.count > sourceMessages.count,
           orderedFacts.count == sourceMessages.count,
           let cachedProjection {
            let sharedCount = sourceMessages.count
            let clampedStart = min(max(0, startIndex), sharedCount)
            let unloadedPrefixIdentical = sourceMessages.withUnsafeBufferPointer { srcBuf in
                messages.withUnsafeBufferPointer { msgBuf in
                    for index in 0..<clampedStart {
                        if srcBuf[index] !== msgBuf[index] { return false }
                    }
                    return true
                }
            }
            if unloadedPrefixIdentical {
                var commonPrefixCount = sharedCount
                for index in clampedStart..<sharedCount {
                    if sourceMessages[index] !== messages[index] || orderedFacts[index]?.identity.matches(messages[index]) != true {
                        commonPrefixCount = index
                        break
                    }
                }
                if commonPrefixCount > max(0, startIndex),
                   let (splitEntryIndex, splitMessageIndex) = findIncrementalSplitPoint(
                       in: cachedProjection,
                       commonUnchangedPrefixCount: commonPrefixCount,
                       startIndex: startIndex,
                       event: event,
                       isGenerationActive: isGenerationActive,
                       streamedMessageIDs: streamedMessageIDs
                   ) {
                    for index in commonPrefixCount..<sharedCount {
                        let message = messages[index]
                        let msgKey = ObjectIdentifier(message)
                        let fact = factsByObjectID[msgKey].flatMap { $0.identity.matches(message) ? $0 : nil }
                            ?? NativeTimelineMessageFacts(message: message, index: index)
                        orderedFacts[index] = fact
                        factsByObjectID[msgKey] = fact
                    }
                    orderedFacts.reserveCapacity(messages.count)
                    for index in sharedCount..<messages.count {
                        let message = messages[index]
                        let msgKey = ObjectIdentifier(message)
                        let fact = factsByObjectID[msgKey].flatMap { $0.identity.matches(message) ? $0 : nil }
                            ?? NativeTimelineMessageFacts(message: message, index: index)
                        orderedFacts.append(fact)
                        factsByObjectID[msgKey] = fact
                    }
                    let episodeBoundariesByAnchor = contextCompactBoundaries.isEmpty
                        ? [:]
                        : Dictionary(grouping: contextCompactBoundaries, by: \.afterMessageId)
                    let increment = NativeTimelineProjector.projectingIncrementalTail(
                        from: cachedProjection,
                        splitEntryIndex: splitEntryIndex,
                        splitMessageIndex: splitMessageIndex,
                        commonUnchangedPrefixCount: commonPrefixCount,
                        messages: messages,
                        orderedFacts: orderedFacts,
                        factsByObjectID: factsByObjectID,
                        event: event,
                        isGenerationActive: isGenerationActive,
                        isRecognizingImages: isRecognizingImages,
                        contextCompactState: contextCompactState,
                        episodeBoundariesByAnchor: episodeBoundariesByAnchor,
                        viewportState: viewportState,
                        displaySettingSignature: displaySettingSignature,
                        generativeUiSettingSignature: generativeUiSettingSignature,
                        renderStateRevision: renderStateRevision,
                        reasoningLevelLabel: reasoningLevelLabel,
                        streamedMessageIDs: streamedMessageIDs,
                        liveTaskTailIDs: liveTaskTailIDs,
                        renderStateStore: renderStateStore,
                        variantInfoProvider: variantInfoProvider,
                        contentHashProvider: contentHashProvider,
                        expandedPhoneToolGroupIDs: expandedPhoneToolGroupIDs
                    )
                    #if DEBUG
                    ChatRenderProbe.record("projection:incremental-tail")
                    #endif
                    recordState(
                        projection: increment,
                        messages: messages,
                        lastID: lastID,
                        structuralKey: key,
                        baseConfigKey: baseConfigKey,
                        prependConfigKey: prependConfigKey,
                        sourceRevision: sourceRevision,
                        renderStateRevision: renderStateRevision,
                        startIndex: startIndex,
                        compactBoundaries: contextCompactBoundaries,
                        liveTaskTailIDs: liveTaskTailIDs,
                        streamedMessageIDs: streamedMessageIDs,
                        event: event,
                        isGenerationActive: isGenerationActive
                    )
                    return increment
                }
            }
        }

        let (
            nextOrderedFacts,
            nextFactsByObjectID,
            commonUnchangedPrefixCount,
            unchangedFlags
        ) = resolveFacts(
            for: messages,
            startIndex: startIndex,
            hasCompactionBoundaries: hasCompactionBoundaries,
            canReuseStructure: canReuseStructure
        )

        // Tool callbacks may replace any assistant message, including a historical
        // one. Reuse only after checking the complete source shape and the loaded
        // rows' mutable metadata; never assume that a tool result belongs to the tail.
        if canReuseStructure, renderRevision == renderStateRevision,
           sourceMessages.count == messages.count,
           orderedFacts.count == nextOrderedFacts.count,
           zip(orderedFacts.indices, zip(orderedFacts, nextOrderedFacts)).allSatisfy({ index, pair in
               let (old, new) = pair
               if sourceMessages[index] === messages[index] && old == nil && new == nil {
                   return true
               }
               guard let old, let new else { return false }
               return (old.identity.message != nil && old.identity.message === new.identity.message) ||
                   (old.messageId == new.messageId &&
                    old.rawRole == MessageRole.assistant &&
                    new.rawRole == old.rawRole)
           }),
           let cachedProjection {
            let clampedStart = min(max(0, startIndex), messages.count)
            var unchangedMessageIDs = Set<String>()
            unchangedMessageIDs.reserveCapacity(max(0, messages.count - clampedStart))
            for index in clampedStart..<messages.count where index < orderedFacts.count && unchangedFlags[index] {
                if let fact = orderedFacts[index] {
                    unchangedMessageIDs.insert(fact.messageId)
                }
            }
            if let increment = NativeTimelineProjector.replacingToolMessages(
                in: cachedProjection, messages: messages, event: event, startIndex: startIndex,
                unchangedMessageIDs: unchangedMessageIDs,
                isGenerationActive: isGenerationActive, viewportState: viewportState,
                displaySettingSignature: displaySettingSignature,
                generativeUiSettingSignature: generativeUiSettingSignature,
                renderStateRevision: renderStateRevision, reasoningLevelLabel: reasoningLevelLabel,
                streamedMessageIDs: streamedMessageIDs, renderStateStore: renderStateStore,
                variantInfoProvider: variantInfoProvider, contentHashProvider: contentHashProvider,
                expandedPhoneToolGroupIDs: expandedPhoneToolGroupIDs,
                liveTaskTailIDs: liveTaskTailIDs,
                factsByObjectID: nextFactsByObjectID
            ) {
                self.orderedFacts = nextOrderedFacts
                self.factsByObjectID = nextFactsByObjectID
                recordState(
                    projection: increment,
                    messages: messages,
                    lastID: lastID,
                    structuralKey: key,
                    baseConfigKey: baseConfigKey,
                    prependConfigKey: prependConfigKey,
                    sourceRevision: sourceRevision,
                    renderStateRevision: renderStateRevision,
                    startIndex: startIndex,
                    compactBoundaries: contextCompactBoundaries,
                    liveTaskTailIDs: liveTaskTailIDs,
                    streamedMessageIDs: streamedMessageIDs,
                    event: event,
                    isGenerationActive: isGenerationActive
                )
                return increment
            }
        }

        // Incremental prefix reuse across structural appends, user sends, stream starts,
        // and generation completion: slice unchanged history before the active turn's
        // breaking user message and project only the tail turn.
        if baseConfigKey == cachedBaseConfigKey,
           !hasCompactionBoundaries,
           self.compactBoundaries == contextCompactBoundaries,
           !sourceMessages.isEmpty,
           !messages.isEmpty,
           commonUnchangedPrefixCount > max(0, startIndex),
           let cachedProjection,
           let (splitEntryIndex, splitMessageIndex) = findIncrementalSplitPoint(
               in: cachedProjection,
               commonUnchangedPrefixCount: commonUnchangedPrefixCount,
               startIndex: startIndex,
               event: event,
               isGenerationActive: isGenerationActive,
               streamedMessageIDs: streamedMessageIDs
           ) {
            let episodeBoundariesByAnchor = contextCompactBoundaries.isEmpty
                ? [:]
                : Dictionary(grouping: contextCompactBoundaries, by: \.afterMessageId)
            let increment = NativeTimelineProjector.projectingIncrementalTail(
                from: cachedProjection,
                splitEntryIndex: splitEntryIndex,
                splitMessageIndex: splitMessageIndex,
                commonUnchangedPrefixCount: commonUnchangedPrefixCount,
                messages: messages,
                orderedFacts: nextOrderedFacts,
                factsByObjectID: nextFactsByObjectID,
                event: event,
                isGenerationActive: isGenerationActive,
                isRecognizingImages: isRecognizingImages,
                contextCompactState: contextCompactState,
                episodeBoundariesByAnchor: episodeBoundariesByAnchor,
                viewportState: viewportState,
                displaySettingSignature: displaySettingSignature,
                generativeUiSettingSignature: generativeUiSettingSignature,
                renderStateRevision: renderStateRevision,
                reasoningLevelLabel: reasoningLevelLabel,
                streamedMessageIDs: streamedMessageIDs,
                liveTaskTailIDs: liveTaskTailIDs,
                renderStateStore: renderStateStore,
                variantInfoProvider: variantInfoProvider,
                contentHashProvider: contentHashProvider,
                expandedPhoneToolGroupIDs: expandedPhoneToolGroupIDs
            )
            #if DEBUG
            ChatRenderProbe.record("projection:incremental-tail")
            #endif
            self.orderedFacts = nextOrderedFacts
            self.factsByObjectID = nextFactsByObjectID
            recordState(
                projection: increment,
                messages: messages,
                lastID: lastID,
                structuralKey: key,
                baseConfigKey: baseConfigKey,
                prependConfigKey: prependConfigKey,
                sourceRevision: sourceRevision,
                renderStateRevision: renderStateRevision,
                startIndex: startIndex,
                compactBoundaries: contextCompactBoundaries,
                liveTaskTailIDs: liveTaskTailIDs,
                streamedMessageIDs: streamedMessageIDs,
                event: event,
                isGenerationActive: isGenerationActive
            )
            return increment
        }

        let projection = NativeTimelineProjector.build(
            messages: messages,
            event: event,
            configurationIssue: configurationIssue,
            isGenerationActive: isGenerationActive,
            isLoading: isLoading,
            isRecognizingImages: isRecognizingImages,
            contextCompactState: contextCompactState,
            contextCompactBoundaries: contextCompactBoundaries,
            viewportState: viewportState,
            displaySettingSignature: displaySettingSignature,
            generativeUiSettingSignature: generativeUiSettingSignature,
            renderStateRevision: renderStateRevision,
            reasoningLevelLabel: reasoningLevelLabel,
            streamedMessageIDs: streamedMessageIDs,
            liveTaskTailIDs: liveTaskTailIDs,
            renderStateStore: renderStateStore,
            variantInfoProvider: variantInfoProvider,
            contentHashProvider: contentHashProvider,
            startIndex: startIndex,
            expandedPhoneToolGroupIDs: expandedPhoneToolGroupIDs,
            factsByObjectID: nextFactsByObjectID
        )
        #if DEBUG
        ChatRenderProbe.record("projection:full-build")
        #endif
        self.orderedFacts = nextOrderedFacts
        self.factsByObjectID = nextFactsByObjectID
        recordState(
            projection: projection,
            messages: messages,
            lastID: lastID,
            structuralKey: key,
            baseConfigKey: baseConfigKey,
            prependConfigKey: prependConfigKey,
            sourceRevision: sourceRevision,
            renderStateRevision: renderStateRevision,
            startIndex: startIndex,
            compactBoundaries: contextCompactBoundaries,
            liveTaskTailIDs: liveTaskTailIDs,
            streamedMessageIDs: streamedMessageIDs,
            event: event,
            isGenerationActive: isGenerationActive
        )
        return projection
    }

    private func boundariesAllowIncrementalPrepend(
        nextBoundaries: [ChatContextCompactBoundary],
        previousProjection: NativeTimelineProjection
    ) -> Bool {
        guard !NativeTimelineProjector.hasCompactionBoundaries(nextBoundaries),
              !NativeTimelineProjector.hasCompactionBoundaries(compactBoundaries) else {
            return false
        }
        if compactBoundaries == nextBoundaries {
            return true
        }
        let existingLoadedIDs = Set(previousProjection.entries.compactMap(\.messageId))
        let previousExisting = compactBoundaries.filter { existingLoadedIDs.contains($0.afterMessageId) }
        let nextExisting = nextBoundaries.filter { existingLoadedIDs.contains($0.afterMessageId) }
        return previousExisting == nextExisting
    }

    private func recordState(
        projection: NativeTimelineProjection,
        messages: [UIMessage],
        lastID: String?,
        structuralKey: Int,
        baseConfigKey: Int,
        prependConfigKey: Int,
        sourceRevision: Int,
        renderStateRevision: UInt64,
        startIndex: Int,
        compactBoundaries: [ChatContextCompactBoundary],
        liveTaskTailIDs: Set<String>,
        streamedMessageIDs: Set<String>,
        event: ChatEvent,
        isGenerationActive: Bool
    ) {
        self.cachedProjection = projection
        if let existingChunks = self.cachedChunks {
            self.previousReusableChunks = existingChunks
        }
        self.cachedChunks = nil
        self.cachedChunksProjectionToken = nil
        self.structuralKey = structuralKey
        self.cachedBaseConfigKey = baseConfigKey
        self.cachedPrependConfigKey = prependConfigKey
        self.pendingPrependCount = 0
        self.messageCount = messages.count
        self.lastMessageID = lastID
        self.sourceRevision = sourceRevision
        self.renderRevision = renderStateRevision
        self.startIndex = startIndex
        self.sourceMessages = messages
        self.compactBoundaries = compactBoundaries
        self.liveTaskTailIDs = liveTaskTailIDs
        self.cachedStreamedMessageIDs = streamedMessageIDs
        self.cachedEvent = event
        self.cachedIsGenerationActive = isGenerationActive
    }

    private func resolveFacts(
        for messages: [UIMessage],
        startIndex: Int,
        hasCompactionBoundaries: Bool,
        canReuseStructure: Bool
    ) -> ([NativeTimelineMessageFacts?], [ObjectIdentifier: NativeTimelineMessageFacts], Int, [Bool]) {
        let clampedStart = max(0, min(startIndex, messages.count))
        let requiredFactsStart = hasCompactionBoundaries ? 0 : clampedStart
        var nextOrdered: [NativeTimelineMessageFacts?] = []
        nextOrdered.reserveCapacity(messages.count)
        var nextByObjectID: [ObjectIdentifier: NativeTimelineMessageFacts] = [:]
        nextByObjectID.reserveCapacity(max(0, messages.count - requiredFactsStart))
        var unchangedFlags: [Bool] = []
        unchangedFlags.reserveCapacity(messages.count)

        let sharedCount = min(sourceMessages.count, messages.count)
        let isPureAppend = !canReuseStructure && messages.count > sourceMessages.count
        let lazyMetadataCutoff: Int
        if !hasCompactionBoundaries,
           !NativeTimelineProjector.hasCompactionBoundaries(self.compactBoundaries),
           self.startIndex == startIndex,
           isPureAppend || startIndex > 0 {
            let upper = isPureAppend
                ? min(orderedFacts.count, sharedCount)
                : min(startIndex, min(orderedFacts.count, sharedCount))
            var foundCutoff = 0
            if upper > 0 {
                for idx in stride(from: upper - 1, through: 0, by: -1) {
                    guard let fact = orderedFacts[idx] else { continue }
                    if sourceMessages[idx] === messages[idx],
                       fact.isVisibleInTimeline,
                       fact.rawRole == MessageRole.user,
                       !fact.isSubAgentResult {
                        foundCutoff = idx
                        break
                    }
                }
            }
            lazyMetadataCutoff = foundCutoff
        } else {
            lazyMetadataCutoff = 0
        }

        var commonPrefixCount = 0
        var prefixBroken = false

        for (index, message) in messages.enumerated() {
            let key = ObjectIdentifier(message)
            if index < requiredFactsStart {
                if !prefixBroken, index < sharedCount, sourceMessages[index] === message {
                    let existing = index < orderedFacts.count ? orderedFacts[index] : nil
                    nextOrdered.append(existing)
                    if let existing { nextByObjectID[key] = existing }
                    unchangedFlags.append(true)
                    commonPrefixCount = index + 1
                } else {
                    prefixBroken = true
                    if let cached = factsByObjectID[key], cached.identity.matches(message) {
                        nextOrdered.append(cached)
                        nextByObjectID[key] = cached
                        unchangedFlags.append(index < sharedCount && sourceMessages[index] === message)
                    } else {
                        nextOrdered.append(nil)
                        unchangedFlags.append(false)
                    }
                }
                continue
            }
            let resolved: NativeTimelineMessageFacts
            if index < lazyMetadataCutoff,
               !prefixBroken,
               index < orderedFacts.count,
               let existing = orderedFacts[index],
               sourceMessages[index] === message {
                resolved = existing
                unchangedFlags.append(true)
                commonPrefixCount = index + 1
            } else if index < orderedFacts.count,
               let existing = orderedFacts[index],
               sourceMessages[index] === message,
               existing.identity.matches(message) {
                resolved = existing
                unchangedFlags.append(true)
                if !prefixBroken && index < sharedCount {
                    commonPrefixCount = index + 1
                }
            } else {
                prefixBroken = true
                unchangedFlags.append(false)
                if let cached = factsByObjectID[key], cached.identity.matches(message) {
                    resolved = cached
                } else {
                    resolved = NativeTimelineMessageFacts(message: message, index: index)
                }
            }
            nextOrdered.append(resolved)
            nextByObjectID[key] = resolved
        }
        return (nextOrdered, nextByObjectID, commonPrefixCount, unchangedFlags)
    }

    private func findIncrementalSplitPoint(
        in projection: NativeTimelineProjection,
        commonUnchangedPrefixCount: Int,
        startIndex: Int,
        event: ChatEvent,
        isGenerationActive: Bool,
        streamedMessageIDs: Set<String>
    ) -> (entryIndex: Int, messageIndex: Int)? {
        let clampedStart = max(0, startIndex)
        var candidateEntryIndex: Int?
        var candidateMessageIndex: Int?
        for entryIndex in projection.entries.indices.reversed() {
            let entry = projection.entries[entryIndex]
            guard entry.kind == .message,
                  let msgIndex = entry.index,
                  msgIndex < commonUnchangedPrefixCount,
                  msgIndex >= clampedStart else { continue }
            // `entry.role == .user` already excludes subagent result rows (which project as `.assistant`).
            if entry.role == MessageRole.user, !entry.isLastMessage, !entry.canAnimateInsertion {
                candidateEntryIndex = entryIndex
                candidateMessageIndex = msgIndex
                break
            }
        }
        guard let splitEntryIndex = candidateEntryIndex,
              let splitMessageIndex = candidateMessageIndex,
              splitEntryIndex > 0 else { return nil }

        let changedStreamIDs = cachedStreamedMessageIDs.symmetricDifference(streamedMessageIDs)
        if !changedStreamIDs.isEmpty {
            for entry in projection.entries[0 ..< splitEntryIndex] {
                if let id = entry.messageId, changedStreamIDs.contains(id) {
                    return nil
                }
            }
        }

        if (event == .toolResultAppended) != (cachedEvent == .toolResultAppended) {
            if orderedFacts[clampedStart ..< splitMessageIndex].contains(where: { $0?.isSubAgentResult == true }) {
                return nil
            }
        }

        if isGenerationActive != cachedIsGenerationActive {
            for entry in projection.entries[0 ..< splitEntryIndex] {
                if case let .head(progress) = entry.assistantTurn, progress.hasPendingToolCall {
                    return nil
                }
            }
        }

        return (splitEntryIndex, splitMessageIndex)
    }

    private func streamingHistoryIsUnchanged(messages: [UIMessage]) -> Bool {
        // SwiftUI can coalesce tool-result and text-delta notifications into one
        // render. A final stream event does not prove that only the tail changed.
        guard sourceMessages.count == messages.count,
              orderedFacts.count == messages.count else { return false }
        let historyCount = max(0, messages.count - 1)
        let metadataCheckStart = min(max(0, startIndex), historyCount)
        for index in 0 ..< historyCount {
            guard sourceMessages[index] === messages[index] else { return false }
            if index >= metadataCheckStart {
                guard orderedFacts[index]?.identity.matches(messages[index]) == true else { return false }
            }
        }
        return true
    }

    /// Tool-call anchors hidden inside collapsed phone-step groups, mapped to the
    /// group id that must expand before the anchor exists. On demand (anchor
    /// requests only).
    func collapsedPhoneToolGroupIDsByAnchor() -> [String: String] {
        guard let entries = cachedProjection?.entries else { return [:] }
        var groupIDs: [String: String] = [:]
        for entry in entries {
            guard let role = entry.phoneToolGroup, let message = entry.message,
                  let messageID = entry.messageId else { continue }
            let isExpanded: Bool
            switch role {
            case let .head(summary): isExpanded = summary.isExpanded
            case let .member(_, expanded): isExpanded = expanded
            }
            guard !isExpanded else { continue }
            for part in message.parts {
                guard let tool = part as? UIMessagePart.Tool,
                      ChatPhoneToolGrouping.isPhoneTool(tool.toolName) else { continue }
                groupIDs[ChatToolCallAnchorTarget.id(messageID: messageID, toolCallID: tool.toolCallId)] = role.groupID
            }
        }
        return groupIDs
    }

    func latestProjectionEntries() -> [NativeTimelineEntry] {
        cachedProjection?.entries ?? []
    }

    func reset(forRevision revision: Int? = nil, preservingPreparedFacts: Bool = false) {
        cachedProjection = nil
        cachedChunks = nil
        previousReusableChunks = nil
        cachedChunksProjectionToken = nil
        structuralKey = nil
        cachedBaseConfigKey = nil
        cachedPrependConfigKey = nil
        messageCount = 0
        lastMessageID = nil
        sourceRevision = nil
        chunkOriginOffset = 0
        lastPrependedRevision = nil
        pendingPrependCount = 0
        sourceMessages = []
        orderedFacts = []
        if !preservingPreparedFacts {
            factsByObjectID.removeAll()
            preparedMessagesSnapshot = []
            preparedWindowStart = 0
        }
        indexedMessagesSnapshot = []
        messageIndexByID.removeAll(keepingCapacity: true)
        compactBoundaries = []
        liveTaskTailIDs = []
        cachedStreamedMessageIDs.removeAll()
        cachedEvent = nil
        cachedIsGenerationActive = false
        lastResetRevision = revision
    }

    private static func prependConfigKey(
        expandedPhoneToolGroupIDs: Set<String>,
        configurationIssue: ChatConfigurationIssue?,
        isGenerationActive: Bool,
        isRecognizingImages: Bool,
        contextCompactState: ChatContextCompactState,
        viewportFarFromBottom: Bool,
        displaySettingSignature: Int,
        generativeUiSettingSignature: Int,
        renderStateRevision: UInt64,
        reasoningLevelLabel: String?,
        liveTaskTailIDs: Set<String>,
        renderStateStore: ChatRenderStateStore
    ) -> Int {
        var key = Hasher()
        key.combine(configurationIssue?.title)
        key.combine(configurationIssue?.message)
        key.combine(isGenerationActive)
        key.combine(isRecognizingImages)
        key.combine(String(describing: contextCompactState.status))
        key.combine(contextCompactState.updatedAt)
        key.combine(contextCompactState.summary)
        key.combine(viewportFarFromBottom)
        key.combine(displaySettingSignature)
        key.combine(generativeUiSettingSignature)
        key.combine(renderStateRevision)
        key.combine(reasoningLevelLabel)
        key.combine(expandedPhoneToolGroupIDs)
        key.combine(liveTaskTailIDs)
        key.combine(ObjectIdentifier(renderStateStore))
        key.combine(renderStateStore.stateMutationCount)
        return key.finalize()
    }

    private static func baseConfigKey(
        expandedPhoneToolGroupIDs: Set<String>,
        configurationIssue: ChatConfigurationIssue?,
        isRecognizingImages: Bool,
        contextCompactState: ChatContextCompactState,
        contextCompactBoundaries: [ChatContextCompactBoundary],
        viewportFarFromBottom: Bool,
        displaySettingSignature: Int,
        generativeUiSettingSignature: Int,
        renderStateRevision: UInt64,
        reasoningLevelLabel: String?,
        startIndex: Int,
        liveTaskTailIDs: Set<String>,
        renderStateStore: ChatRenderStateStore
    ) -> Int {
        var key = Hasher()
        key.combine(configurationIssue?.title)
        key.combine(configurationIssue?.message)
        key.combine(isRecognizingImages)
        key.combine(String(describing: contextCompactState.status))
        key.combine(contextCompactState.updatedAt)
        key.combine(contextCompactState.summary)
        for boundary in contextCompactBoundaries {
            key.combine(boundary.id)
            key.combine(boundary.afterMessageId)
            key.combine(boundary.isEpisodeBoundary)
            key.combine(boundary.state.summary)
            key.combine(String(describing: boundary.state.status))
        }
        key.combine(viewportFarFromBottom)
        key.combine(displaySettingSignature)
        key.combine(generativeUiSettingSignature)
        key.combine(renderStateRevision)
        key.combine(reasoningLevelLabel)
        key.combine(expandedPhoneToolGroupIDs)
        key.combine(startIndex)
        key.combine(liveTaskTailIDs)
        key.combine(ObjectIdentifier(renderStateStore))
        key.combine(renderStateStore.stateMutationCount)
        return key.finalize()
    }

    private static func structuralKey(
        expandedPhoneToolGroupIDs: Set<String>,
        configurationIssue: ChatConfigurationIssue?,
        isGenerationActive: Bool,
        isLoading: Bool,
        isRecognizingImages: Bool,
        contextCompactState: ChatContextCompactState,
        contextCompactBoundaries: [ChatContextCompactBoundary],
        displaySettingSignature: Int,
        generativeUiSettingSignature: Int,
        reasoningLevelLabel: String?
    ) -> Int {
        var key = Hasher()
        key.combine(configurationIssue?.title)
        key.combine(configurationIssue?.message)
        key.combine(isGenerationActive)
        key.combine(isLoading)
        key.combine(isRecognizingImages)
        key.combine(String(describing: contextCompactState.status))
        key.combine(contextCompactState.updatedAt)
        key.combine(contextCompactState.summary)
        for boundary in contextCompactBoundaries {
            key.combine(boundary.id)
            key.combine(boundary.afterMessageId)
        }
        key.combine(displaySettingSignature)
        key.combine(generativeUiSettingSignature)
        key.combine(reasoningLevelLabel)
        key.combine(expandedPhoneToolGroupIDs)
        return key.finalize()
    }
}
