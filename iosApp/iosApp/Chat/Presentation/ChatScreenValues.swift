import SwiftUI
import Shared
import UIKit
import UniformTypeIdentifiers
import PhotosUI

struct SiteMemoryApprovalLayoutSignal: Equatable {
    let requestID: String?
    let availableHeight: CGFloat
    let minimumHeight: CGFloat
}

enum ComposerPanel: String, Identifiable {
    case thinking
    case context

    var id: String { rawValue }
}

/// Reference-backed immutable ID set so SwiftUI `AG::LayoutDescriptor::Compare`
/// checks pointer identity in O(1) instead of element-by-element Set equality
/// across thousands of historical message IDs on every `ChatView` evaluation.
final class ChatMessageIDSetBox: Equatable, Sendable {
    static let empty = ChatMessageIDSetBox([])
    let set: Set<String>

    init(_ set: Set<String>) {
        self.set = set
    }

    static func == (lhs: ChatMessageIDSetBox, rhs: ChatMessageIDSetBox) -> Bool {
        if lhs === rhs { return true }
        return lhs.set == rhs.set
    }
}

struct ChatListSummarySnapshot: Equatable {
    var hasMessages = false
    var awaitingFirstAssistantChunk = false
    var lastAssistantHasOpenReasoning = false
    var firstUserTitleSeed: String?
    var isAtEmptyEpisodeBoundary = false
    var activeToolStep: ChatToolStepModel?
    var failedToolStep: ChatToolStepModel?
    var webMountRecentUserTurnStartMillis: Int64?
    var browserTaskTitleCandidate: String?
    /// 当前分支的消息 ID：产物架据此过滤可见收藏。流式追加不改变集合，
    /// 因而不会让根视图随每个 chunk 重算。
    var messageIDsBox: ChatMessageIDSetBox = .empty
    var messageIDs: Set<String> {
        get { messageIDsBox.set }
        set {
            if messageIDsBox.set != newValue {
                messageIDsBox = ChatMessageIDSetBox(newValue)
            }
        }
    }
    /// 符合回顾口径（`ChatMessageProjector.isConversationMessage`）的 user 消息数，
    /// 与 `ConversationRecapLogic.eligible` 判据一致，供 topBar 免读 `viewModel.messages`。
    var userMessageCount = 0
    /// 最后一条消息的稳定 id，与 `ConversationRecapLogic.isStale` 判据一致。
    var lastMessageID: String?
    var lastMessageIsAssistant = false
    var messageIDsBeforeLatestUserBox: ChatMessageIDSetBox = .empty
    var messageIDsBeforeLatestUser: Set<String> {
        get { messageIDsBeforeLatestUserBox.set }
        set {
            if messageIDsBeforeLatestUserBox.set != newValue {
                messageIDsBeforeLatestUserBox = ChatMessageIDSetBox(newValue)
            }
        }
    }

    mutating func updateTimelineAnchors(from messages: [UIMessage]) {
        lastMessageID = messages.last.map(ChatMessageProjector.messageId(for:))
        lastMessageIsAssistant = messages.last?.role == MessageRole.assistant
        let lastUserIndex = messages.lastIndex {
            $0.role == MessageRole.user && ChatMessageProjector.isConversationMessage($0)
        } ?? messages.startIndex
        messageIDsBeforeLatestUserBox = ChatMessageIDSetBox(
            Set(messages[..<lastUserIndex].map(ChatMessageProjector.messageId(for:)))
        )
    }

    func timelineActivityAnchor(rawAnchor: String, hasAssistant: Bool, isTargetedFollowup: Bool) -> (messageID: String, hasAssistant: Bool) {
        if !isTargetedFollowup, messageIDsBeforeLatestUserBox.set.contains(rawAnchor), let lastMessageID {
            return (lastMessageID, lastMessageIsAssistant)
        }
        return (rawAnchor, hasAssistant)
    }

    /// 当前会话的回顾分支标识（依赖 `conversation.messageNodes` 的 variant 选择，
    /// 不依赖消息内容），随会话切换 / 分支变化刷新。
    var recapBranchID = ""
    var inChatActiveTaskCount = 0
    var inChatNeedsAttentionCount = 0

    // 手写 == 只比较 UI 使用的字段。activeToolStep 的流式 tool output 不参与比较，
    // 避免每个 chunk 刷新根视图；稳定 id 保留给活动岛终态匹配。WebMount 摘要仅在
    // 卡片展示值或会话保留边界变化时触发更新。
    static func == (lhs: ChatListSummarySnapshot, rhs: ChatListSummarySnapshot) -> Bool {
        lhs.hasMessages == rhs.hasMessages &&
            lhs.awaitingFirstAssistantChunk == rhs.awaitingFirstAssistantChunk &&
            lhs.lastAssistantHasOpenReasoning == rhs.lastAssistantHasOpenReasoning &&
            lhs.firstUserTitleSeed == rhs.firstUserTitleSeed &&
            lhs.isAtEmptyEpisodeBoundary == rhs.isAtEmptyEpisodeBoundary &&
            lhs.webMountRecentUserTurnStartMillis == rhs.webMountRecentUserTurnStartMillis &&
            lhs.browserTaskTitleCandidate == rhs.browserTaskTitleCandidate &&
            lhs.messageIDsBox == rhs.messageIDsBox &&
            lhs.userMessageCount == rhs.userMessageCount &&
            lhs.lastMessageID == rhs.lastMessageID &&
            lhs.lastMessageIsAssistant == rhs.lastMessageIsAssistant &&
            lhs.messageIDsBeforeLatestUserBox == rhs.messageIDsBeforeLatestUserBox &&
            lhs.recapBranchID == rhs.recapBranchID &&
            lhs.inChatActiveTaskCount == rhs.inChatActiveTaskCount &&
            lhs.inChatNeedsAttentionCount == rhs.inChatNeedsAttentionCount &&
            lhs.activeToolStep?.id == rhs.activeToolStep?.id &&
            lhs.activeToolStep?.title == rhs.activeToolStep?.title &&
            lhs.activeToolStep?.detail == rhs.activeToolStep?.detail &&
            lhs.activeToolStep?.state == rhs.activeToolStep?.state &&
            lhs.activeToolStep?.systemImage == rhs.activeToolStep?.systemImage &&
            lhs.activeToolStep?.visualKind == rhs.activeToolStep?.visualKind &&
            lhs.failedToolStep?.id == rhs.failedToolStep?.id
    }
}

/// Incremental history-level summary cache for `ChatView.refreshChatListSummary`.
/// Reuses `ChatMessageIDSetBox` references on unchanged/tail-replaced arrays so
/// long conversations (2,000+ messages) stay O(1) on tool results and status bumps.
@MainActor
final class ChatListSummaryHistoryCache {
    let scanCache = ChatListSummaryScanCache()
    struct SummarySlice {
        let messageIDsBox: ChatMessageIDSetBox
        let messageIDsBeforeLatestUserBox: ChatMessageIDSetBox
        let userMessageCount: Int
        let lastMessageID: String?
        let lastMessageIsAssistant: Bool
        let isAtEmptyEpisodeBoundary: Bool
    }

    private var lastMessages: [UIMessage] = []
    private var messageIDsBox: ChatMessageIDSetBox = .empty
    private var messageIDsBeforeLatestUserBox: ChatMessageIDSetBox = .empty
    private var userMessageCount = 0
    private var lastMessageID: String?
    private var lastMessageIsAssistant = false
    private var lastConversationId: String?
    private var lastEpisodeMutationRevision: UInt64 = 0
    private var isAtEmptyEpisodeBoundary = false

    #if DEBUG
    private(set) var prependFastPathHitsForTesting = 0
    #endif

    func resolve(
        messages: [UIMessage],
        conversationId: String?,
        episodeStore: ChatEpisodeStore = .shared
    ) -> SummarySlice {
        let episodeRevision = episodeStore.mutationRevision
        let episodeContextUnchanged =
            conversationId == lastConversationId && episodeRevision == lastEpisodeMutationRevision

        if messages.isEmpty {
            if !lastMessages.isEmpty || !episodeContextUnchanged {
                lastMessages = []
                messageIDsBox = .empty
                messageIDsBeforeLatestUserBox = .empty
                userMessageCount = 0
                lastMessageID = nil
                lastMessageIsAssistant = false
                lastConversationId = conversationId
                lastEpisodeMutationRevision = episodeRevision
                isAtEmptyEpisodeBoundary = ChatView.resolvedIsAtEmptyEpisodeBoundary(
                    conversationId: conversationId,
                    messages: messages,
                    episodeStore: episodeStore
                )
            }
            return currentSlice()
        }

        // Fast path 1: exact same message references (e.g. runActivityRevision / isGenerationActive changes).
        if messages.count == lastMessages.count,
           Self.prefixIdentical(messages, lastMessages, count: messages.count) {
            if !episodeContextUnchanged {
                lastConversationId = conversationId
                lastEpisodeMutationRevision = episodeRevision
                isAtEmptyEpisodeBoundary = ChatView.resolvedIsAtEmptyEpisodeBoundary(
                    conversationId: conversationId,
                    messages: messages,
                    episodeStore: episodeStore
                )
            }
            return currentSlice()
        }

        // Fast path 2: only the tail message was replaced with the same message ID and role
        // (e.g. toolResultAppended, toolCallStarted, assistantStreamClosed).
        if messages.count == lastMessages.count,
           Self.prefixIdentical(messages, lastMessages, count: messages.count - 1) {
            let newTail = messages[messages.count - 1]
            let oldTail = lastMessages[messages.count - 1]
            let newTailID = ChatMessageProjector.messageId(for: newTail)
            if newTailID == lastMessageID && newTail.role == oldTail.role {
                let oldWasUserConv = oldTail.role == MessageRole.user && ChatMessageProjector.isConversationMessage(oldTail)
                let newIsUserConv = newTail.role == MessageRole.user && ChatMessageProjector.isConversationMessage(newTail)
                if oldWasUserConv == newIsUserConv {
                    lastMessages = messages
                    if !episodeContextUnchanged || isAtEmptyEpisodeBoundary {
                        lastConversationId = conversationId
                        lastEpisodeMutationRevision = episodeRevision
                        isAtEmptyEpisodeBoundary = ChatView.resolvedIsAtEmptyEpisodeBoundary(
                            conversationId: conversationId,
                            messages: messages,
                            episodeStore: episodeStore
                        )
                    }
                    return currentSlice()
                }
            }
        }

        // Fast path 3: pure single-message append (e.g. user send or new assistant bubble).
        if messages.count == lastMessages.count + 1,
           Self.prefixIdentical(messages, lastMessages, count: lastMessages.count) {
            let added = messages[messages.count - 1]
            let addedID = ChatMessageProjector.messageId(for: added)
            let isUserConv = added.role == MessageRole.user && ChatMessageProjector.isConversationMessage(added)
            if isUserConv {
                userMessageCount += 1
                // All messages preceding this newly appended user message are exactly the previous ID set.
                messageIDsBeforeLatestUserBox = messageIDsBox
            }
            var nextIDs = messageIDsBox.set
            if nextIDs.insert(addedID).inserted {
                messageIDsBox = ChatMessageIDSetBox(nextIDs)
            }
            lastMessageID = addedID
            lastMessageIsAssistant = added.role == MessageRole.assistant
            lastMessages = messages
            if !episodeContextUnchanged || isAtEmptyEpisodeBoundary {
                lastConversationId = conversationId
                lastEpisodeMutationRevision = episodeRevision
                isAtEmptyEpisodeBoundary = ChatView.resolvedIsAtEmptyEpisodeBoundary(
                    conversationId: conversationId,
                    messages: messages,
                    episodeStore: episodeStore
                )
            }
            return currentSlice()
        }

        // Fast path 4: pure older-history prepend (e.g. scroll-up pagination loading ~60 older messages).
        // Only scan the newly prepended slice instead of re-bridging 200-400+ historical messages.
        if !lastMessages.isEmpty,
           conversationId == lastConversationId,
           messages.count > lastMessages.count {
            let prependedCount = messages.count - lastMessages.count
            if Self.suffixIdentical(messages, matching: lastMessages, offset: prependedCount) {
                #if DEBUG
                prependFastPathHitsForTesting += 1
                #endif
                var nextAllIDs = messageIDsBox.set
                var prependedUserCount = 0
                if userMessageCount > 0 {
                    // Latest user message remains in the existing suffix, so all prepended rows precede it.
                    var nextBeforeUserIDs = messageIDsBeforeLatestUserBox.set
                    for index in 0..<prependedCount {
                        let message = messages[index]
                        let id = ChatMessageProjector.messageId(for: message)
                        nextAllIDs.insert(id)
                        nextBeforeUserIDs.insert(id)
                        if message.role == MessageRole.user && ChatMessageProjector.isConversationMessage(message) {
                            prependedUserCount += 1
                        }
                    }
                    if nextBeforeUserIDs.count != messageIDsBeforeLatestUserBox.set.count {
                        messageIDsBeforeLatestUserBox = ChatMessageIDSetBox(nextBeforeUserIDs)
                    }
                } else {
                    let prependedLastUserIndex = messages[0..<prependedCount].lastIndex {
                        $0.role == MessageRole.user && ChatMessageProjector.isConversationMessage($0)
                    } ?? 0
                    var nextBeforeUserIDs: Set<String> = []
                    nextBeforeUserIDs.reserveCapacity(prependedLastUserIndex)
                    for index in 0..<prependedCount {
                        let message = messages[index]
                        let id = ChatMessageProjector.messageId(for: message)
                        nextAllIDs.insert(id)
                        if index < prependedLastUserIndex {
                            nextBeforeUserIDs.insert(id)
                        }
                        if message.role == MessageRole.user && ChatMessageProjector.isConversationMessage(message) {
                            prependedUserCount += 1
                        }
                    }
                    if messageIDsBeforeLatestUserBox.set != nextBeforeUserIDs {
                        messageIDsBeforeLatestUserBox = ChatMessageIDSetBox(nextBeforeUserIDs)
                    }
                }
                if nextAllIDs.count != messageIDsBox.set.count {
                    messageIDsBox = ChatMessageIDSetBox(nextAllIDs)
                }
                userMessageCount += prependedUserCount
                lastMessages = messages
                lastConversationId = conversationId
                lastEpisodeMutationRevision = episodeRevision
                isAtEmptyEpisodeBoundary = ChatView.resolvedIsAtEmptyEpisodeBoundary(
                    conversationId: conversationId,
                    messages: messages,
                    episodeStore: episodeStore
                )
                return currentSlice()
            }
        }

        // Full rebuild for conversation switch, branch switch, deletion, or middle-history edit.
        let lastUserIndex = messages.lastIndex {
            $0.role == MessageRole.user && ChatMessageProjector.isConversationMessage($0)
        } ?? messages.startIndex
        var allIDs: Set<String> = []
        allIDs.reserveCapacity(messages.count)
        var beforeUserIDs: Set<String> = []
        beforeUserIDs.reserveCapacity(lastUserIndex)
        var nextUserCount = 0
        for (index, message) in messages.enumerated() {
            let id = ChatMessageProjector.messageId(for: message)
            allIDs.insert(id)
            if index < lastUserIndex {
                beforeUserIDs.insert(id)
            }
            if message.role == MessageRole.user && ChatMessageProjector.isConversationMessage(message) {
                nextUserCount += 1
            }
        }
        if messageIDsBox.set != allIDs {
            messageIDsBox = ChatMessageIDSetBox(allIDs)
        }
        if messageIDsBeforeLatestUserBox.set != beforeUserIDs {
            messageIDsBeforeLatestUserBox = ChatMessageIDSetBox(beforeUserIDs)
        }
        userMessageCount = nextUserCount
        lastMessageID = messages.last.map(ChatMessageProjector.messageId(for:))
        lastMessageIsAssistant = messages.last?.role == MessageRole.assistant
        lastMessages = messages
        lastConversationId = conversationId
        lastEpisodeMutationRevision = episodeRevision
        isAtEmptyEpisodeBoundary = ChatView.resolvedIsAtEmptyEpisodeBoundary(
            conversationId: conversationId,
            messages: messages,
            episodeStore: episodeStore
        )
        return currentSlice()
    }

    private func currentSlice() -> SummarySlice {
        SummarySlice(
            messageIDsBox: messageIDsBox,
            messageIDsBeforeLatestUserBox: messageIDsBeforeLatestUserBox,
            userMessageCount: userMessageCount,
            lastMessageID: lastMessageID,
            lastMessageIsAssistant: lastMessageIsAssistant,
            isAtEmptyEpisodeBoundary: isAtEmptyEpisodeBoundary
        )
    }

    private static func prefixIdentical(_ lhs: [UIMessage], _ rhs: [UIMessage], count: Int) -> Bool {
        for index in 0..<count {
            if lhs[index] !== rhs[index] {
                return false
            }
        }
        return true
    }

    private static func suffixIdentical(_ messages: [UIMessage], matching previous: [UIMessage], offset: Int) -> Bool {
        for index in 0..<previous.count {
            if messages[offset + index] !== previous[index] {
                return false
            }
        }
        return true
    }
}

/// Keeps the counts and grouped task segments used by the chat chrome independent of repeated body evaluations.
@MainActor
final class ChatTaskCountCache {
    struct Counts: Equatable {
        var active = 0
        var needsAttention = 0
    }

    private struct Entry {
        let message: UIMessage
        let id: String
        let hasTools: Bool
        let identity: ChatMessageContentIdentity?
        let isGeneratingTail: Bool
        let counts: Counts
        let taskGroups: [ChatTaskRunSegment]
    }

    private var entries: [String: Entry] = [:]
    private var orderedMessages: [UIMessage] = []
    private var orderedEntries: [Entry?] = []
    private var toolBearingIndices: [Int] = []
    private var lastIsGenerationActive = false
    private var lastTotal = Counts()
    private(set) var latestTaskSegments: [ChatTaskRunSegment] = []

    #if DEBUG
    var cachedEntryCountForTesting: Int { entries.count }
    private(set) var prependFastPathHitsForTesting = 0
    #endif

    func counts(messages: [UIMessage], isGenerationActive: Bool) -> Counts {
        refresh(messages: messages, isGenerationActive: isGenerationActive).counts
    }

    func taskSegments(messages: [UIMessage], isGenerationActive: Bool) -> [ChatTaskRunSegment] {
        refresh(messages: messages, isGenerationActive: isGenerationActive).segments
    }

    private func computeEntry(for message: UIMessage, id: String, isTail: Bool) -> Entry {
        let hasTools = message.parts.contains(where: { $0 is UIMessagePart.Tool })
        var next = Counts()
        var groups: [ChatTaskRunSegment] = []
        if hasTools {
            let segments = ChatTaskStreamGrouping.segments(
                for: message, messageID: id, isGeneratingTail: isTail
            )
            for case .taskGroup(let group) in segments where group.hasTools {
                groups.append(group)
                if group.rollupState.isLive { next.active += 1 }
                if group.rollupState.isFailureOrNeedsUser { next.needsAttention += 1 }
            }
        }
        return Entry(
            message: message,
            id: id,
            hasTools: hasTools,
            identity: hasTools ? ChatMessageContentIdentity(message) : nil,
            isGeneratingTail: isTail,
            counts: next,
            taskGroups: groups
        )
    }

    private func refresh(messages: [UIMessage], isGenerationActive: Bool) -> (counts: Counts, segments: [ChatTaskRunSegment]) {
        // Incremental fast path when message count is unchanged or appended by 1:
        // non-tool historical assistant messages cannot gain tools on an immutable UIMessage,
        // so skip KMP messageId and part.metadata bridging on them completely.
        if !orderedMessages.isEmpty,
           (messages.count == orderedMessages.count || messages.count == orderedMessages.count + 1) {
            let sharedCount = orderedMessages.count
            let isAppend = messages.count == sharedCount + 1
            let lastIndex = messages.count - 1
            var changedIndices: [Int] = []
            for index in 0..<sharedCount {
                let message = messages[index]
                let wasTail = orderedEntries[index]?.isGeneratingTail ?? false
                let isTail = isGenerationActive && index == lastIndex
                if message !== orderedMessages[index] || wasTail != isTail {
                    changedIndices.append(index)
                }
            }
            // Check in-place part.metadata mutations ONLY on tool-bearing historical rows.
            for index in toolBearingIndices where index < sharedCount {
                guard let entry = orderedEntries[index],
                      entry.message === messages[index],
                      let identity = entry.identity,
                      !identity.matches(messages[index]) else { continue }
                if !changedIndices.contains(index) {
                    changedIndices.append(index)
                }
            }
            if !isAppend && changedIndices.isEmpty && lastIsGenerationActive == isGenerationActive {
                return (lastTotal, latestTaskSegments)
            }
            if changedIndices.count <= 8 {
                if isAppend {
                    orderedMessages.append(messages[lastIndex])
                    orderedEntries.append(nil)
                    changedIndices.append(lastIndex)
                }
                var toolIndicesChanged = false
                // Evict the previous entries before inserting replacements. Clearing
                // them together also handles messages moving between changed indices.
                for index in changedIndices {
                    if let previous = orderedEntries[index] {
                        entries.removeValue(forKey: previous.id)
                    }
                }
                for index in changedIndices {
                    let message = messages[index]
                    orderedMessages[index] = message
                    let previous = orderedEntries[index]
                    if let previous {
                        lastTotal.active -= previous.counts.active
                        lastTotal.needsAttention -= previous.counts.needsAttention
                    }
                    guard message.role == MessageRole.assistant else {
                        if previous?.hasTools == true { toolIndicesChanged = true }
                        orderedEntries[index] = nil
                        continue
                    }
                    let id = (previous?.message === message)
                        ? (previous?.id ?? ChatMessageProjector.messageId(for: message))
                        : ChatMessageProjector.messageId(for: message)
                    let isTail = isGenerationActive && index == lastIndex
                    let updated = computeEntry(for: message, id: id, isTail: isTail)
                    if (previous?.hasTools ?? false) != updated.hasTools {
                        toolIndicesChanged = true
                    }
                    orderedEntries[index] = updated
                    entries[id] = updated
                    lastTotal.active += updated.counts.active
                    lastTotal.needsAttention += updated.counts.needsAttention
                }
                if toolIndicesChanged {
                    toolBearingIndices = orderedEntries.indices.filter { orderedEntries[$0]?.hasTools == true }
                }
                lastIsGenerationActive = isGenerationActive
                var collectedGroups: [ChatTaskRunSegment] = []
                for index in toolBearingIndices.reversed() {
                    if let groups = orderedEntries[index]?.taskGroups, !groups.isEmpty {
                        collectedGroups.append(contentsOf: groups.reversed())
                    }
                }
                latestTaskSegments = collectedGroups
                return (lastTotal, collectedGroups)
            }
        }

        // Incremental prepend fast path when older history is prepended ahead of the exact previous suffix
        // (e.g. scroll-up pagination loading ~60 older messages): scan only `0..<prependedCount` and shift
        // existing tool-bearing indices instead of re-bridging all 200-400+ historical messages.
        if !orderedMessages.isEmpty, messages.count > orderedMessages.count {
            let prependedCount = messages.count - orderedMessages.count
            var suffixMatches = true
            for index in 0..<orderedMessages.count {
                if messages[prependedCount + index] !== orderedMessages[index] {
                    suffixMatches = false
                    break
                }
            }
            if suffixMatches {
                var existingToolMutated = false
                for oldIndex in toolBearingIndices where oldIndex < orderedEntries.count {
                    if let entry = orderedEntries[oldIndex],
                       let identity = entry.identity,
                       !identity.matches(orderedMessages[oldIndex]) {
                        existingToolMutated = true
                        break
                    }
                }
                if !existingToolMutated {
                    #if DEBUG
                    prependFastPathHitsForTesting += 1
                    #endif
                    var prefixEntries: [Entry?] = Array(repeating: nil, count: prependedCount)
                    var prefixToolIndices: [Int] = []
                    var prefixTotal = Counts()
                    for index in 0..<prependedCount {
                        let message = messages[index]
                        guard message.role == MessageRole.assistant else { continue }
                        let id = ChatMessageProjector.messageId(for: message)
                        let entry = computeEntry(for: message, id: id, isTail: false)
                        if entries[id] == nil {
                            entries[id] = entry
                        }
                        prefixEntries[index] = entry
                        if entry.hasTools {
                            prefixToolIndices.append(index)
                        }
                        prefixTotal.active += entry.counts.active
                        prefixTotal.needsAttention += entry.counts.needsAttention
                    }
                    orderedMessages = messages
                    orderedEntries = prefixEntries + orderedEntries
                    toolBearingIndices = prefixToolIndices + toolBearingIndices.map { $0 + prependedCount }
                    lastTotal.active += prefixTotal.active
                    lastTotal.needsAttention += prefixTotal.needsAttention

                    var tailMutated = false
                    if lastIsGenerationActive != isGenerationActive {
                        let tailIndex = messages.count - 1
                        let tailMessage = messages[tailIndex]
                        if tailMessage.role == MessageRole.assistant {
                            let previousTail = orderedEntries[tailIndex]
                            let tailId = previousTail?.id ?? ChatMessageProjector.messageId(for: tailMessage)
                            let updatedTail = computeEntry(for: tailMessage, id: tailId, isTail: isGenerationActive)
                            if let previousTail {
                                lastTotal.active -= previousTail.counts.active
                                lastTotal.needsAttention -= previousTail.counts.needsAttention
                            }
                            orderedEntries[tailIndex] = updatedTail
                            entries[tailId] = updatedTail
                            lastTotal.active += updatedTail.counts.active
                            lastTotal.needsAttention += updatedTail.counts.needsAttention
                            if (previousTail?.hasTools ?? false) != updatedTail.hasTools {
                                toolBearingIndices = orderedEntries.indices.filter { orderedEntries[$0]?.hasTools == true }
                            }
                            tailMutated = true
                        }
                        lastIsGenerationActive = isGenerationActive
                    }

                    if !prefixToolIndices.isEmpty || tailMutated {
                        var collectedGroups: [ChatTaskRunSegment] = []
                        for index in toolBearingIndices.reversed() {
                            if let groups = orderedEntries[index]?.taskGroups, !groups.isEmpty {
                                collectedGroups.append(contentsOf: groups.reversed())
                            }
                        }
                        latestTaskSegments = collectedGroups
                    }
                    return (lastTotal, latestTaskSegments)
                }
            }
        }

        let lastID = messages.last.map(ChatMessageProjector.messageId(for:))
        var retainedIDs: Set<String> = []
        retainedIDs.reserveCapacity(messages.count / 2 + 1)
        var total = Counts()
        var collectedGroups: [ChatTaskRunSegment] = []
        var nextOrderedEntries: [Entry?] = Array(repeating: nil, count: messages.count)
        var nextToolIndices: [Int] = []
        for (index, message) in messages.enumerated() {
            guard message.role == MessageRole.assistant else { continue }
            let id = ChatMessageProjector.messageId(for: message)
            retainedIDs.insert(id)
            let isTail = isGenerationActive && id == lastID
            let entry: Entry
            if let cached = entries[id], cached.isGeneratingTail == isTail,
               cached.message === message,
               (!cached.hasTools || cached.identity?.matches(message) == true) {
                entry = cached
            } else {
                entry = computeEntry(for: message, id: id, isTail: isTail)
                entries[id] = entry
            }
            nextOrderedEntries[index] = entry
            if entry.hasTools {
                nextToolIndices.append(index)
            }
            total.active += entry.counts.active
            total.needsAttention += entry.counts.needsAttention
            if !entry.taskGroups.isEmpty {
                collectedGroups.append(contentsOf: entry.taskGroups)
            }
        }
        if entries.count != retainedIDs.count {
            entries = entries.filter { retainedIDs.contains($0.key) }
        }
        orderedMessages = messages
        orderedEntries = nextOrderedEntries
        toolBearingIndices = nextToolIndices
        lastIsGenerationActive = isGenerationActive
        lastTotal = total
        let reversed = Array(collectedGroups.reversed())
        latestTaskSegments = reversed
        return (total, reversed)
    }
}

struct ChatMessageEditSheet: View {
    static let horizontalOuterPadding: CGFloat = 16
    static let topOuterPadding: CGFloat = 12
    static let bottomOuterPadding: CGFloat = 16
    static let editorHorizontalInnerPadding: CGFloat = 10
    static let editorVerticalInnerPadding: CGFloat = 6
    static let defaultMaxEditorHeight: CGFloat = 320
    private static let navigationHeaderHeight: CGFloat = 56

    let messageId: String
    private let initialDraftText: String
    let onSubmit: (String, String) -> Void
    let onCancel: () -> Void

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var text: String
    @State private var containerWidth: CGFloat = 393

    init(
        draft: ChatMessageEditDraft,
        onSubmit: @escaping (String, String) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.messageId = draft.messageId
        self.initialDraftText = draft.text
        self.onSubmit = onSubmit
        self.onCancel = onCancel
        self._text = State(initialValue: draft.text)
    }

    static func editorHeight(
        for text: String,
        availableWidth: CGFloat = 393,
        dynamicTypeSize: DynamicTypeSize = .large,
        maxEditorHeight: CGFloat = defaultMaxEditorHeight
    ) -> CGFloat {
        let category = UIContentSizeCategory(dynamicTypeSize)
        let traits = UITraitCollection(preferredContentSizeCategory: category)
        let font = UIFont.preferredFont(forTextStyle: .body, compatibleWith: traits)
        let lineHeight = ceil(font.lineHeight)
        let minHeight = max(84, ceil(lineHeight * 3.0 + 24))
        let effectiveMaxHeight = max(minHeight + lineHeight * 2, maxEditorHeight)

        let textTrackWidth = max(
            120,
            availableWidth - (horizontalOuterPadding * 2) - (editorHorizontalInnerPadding * 2) - 10
        )
        let sample = text.isEmpty ? " " : (text.hasSuffix("\n") ? text + " " : text)
        let measured = (sample as NSString).boundingRect(
            with: CGSize(width: textTrackWidth, height: 10_000),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: font],
            context: nil
        ).height
        let paddedHeight = ceil(measured + (editorVerticalInnerPadding * 2) + 16)
        return min(max(paddedHeight, minHeight), effectiveMaxHeight)
    }

    static func preferredSheetHeight(
        for text: String,
        availableWidth: CGFloat = 393,
        dynamicTypeSize: DynamicTypeSize = .large
    ) -> CGFloat {
        let editorH = editorHeight(
            for: text,
            availableWidth: availableWidth,
            dynamicTypeSize: dynamicTypeSize
        )
        let total = navigationHeaderHeight + topOuterPadding + editorH + bottomOuterPadding + 8
        return min(max(ceil(total), 184), 440)
    }

    static func presentationDetents(
        for text: String,
        availableWidth: CGFloat = 393,
        dynamicTypeSize: DynamicTypeSize = .large
    ) -> Set<PresentationDetent> {
        let fitted = preferredSheetHeight(
            for: text,
            availableWidth: availableWidth,
            dynamicTypeSize: dynamicTypeSize
        )
        return [.height(fitted), .medium, .large]
    }

    private var currentEditorHeight: CGFloat {
        Self.editorHeight(
            for: text,
            availableWidth: containerWidth,
            dynamicTypeSize: dynamicTypeSize
        )
    }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 0) {
                TextEditor(text: $text)
                    .font(.body)
                    .foregroundStyle(AmberTheme.foreground)
                    .scrollContentBackground(.hidden)
                    .padding(.horizontal, Self.editorHorizontalInnerPadding)
                    .padding(.vertical, Self.editorVerticalInnerPadding)
                    .frame(height: currentEditorHeight, alignment: .top)
                    .background(
                        AmberTheme.surface,
                        in: RoundedRectangle(cornerRadius: 14, style: .continuous)
                    )
                    .overlay {
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .stroke(AmberTheme.borderSoft, lineWidth: 0.8)
                    }
                    .accessibilityIdentifier("chat.messageEdit.editor")

                Spacer(minLength: 0)
            }
            .padding(.horizontal, Self.horizontalOuterPadding)
            .padding(.top, Self.topOuterPadding)
            .padding(.bottom, Self.bottomOuterPadding)
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .onGeometryChange(for: CGFloat.self) { proxy in
                proxy.size.width
            } action: { newWidth in
                if newWidth > 0, abs(newWidth - containerWidth) > 0.5 {
                    containerWidth = newWidth
                }
            }
            .navigationTitle("编辑消息")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消", action: onCancel)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("发送") {
                        onSubmit(messageId, text)
                    }
                    .disabled(trimmedText.isEmpty)
                }
            }
        }
        .onChange(of: initialDraftText) { _, newValue in
            if text != newValue {
                text = newValue
            }
        }
        .presentationDetents(
            Self.presentationDetents(
                for: text,
                availableWidth: containerWidth,
                dynamicTypeSize: dynamicTypeSize
            )
        )
        .presentationDragIndicator(.visible)
        .interactiveDismissDisabled(false)
        .presentationBackground(.regularMaterial)
        .presentationCornerRadius(30)
        .presentationContentInteraction(.resizes)
        .scrollDismissesKeyboard(.interactively)
    }

    private var trimmedText: String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

struct ChatMessageEditDraft: Identifiable {
    let messageId: String
    var text: String

    var id: String { messageId }
}

@MainActor
struct ChatContextControl: View {
    let viewModel: ChatViewModel
    @Binding var isPresented: Bool
    let jevSummaryRunId: String?
    var isVisible: Bool = true
    let onOpen: () -> Void

    var body: some View {
        if isVisible || isPresented {
            let snapshot = viewModel.contextSnapshot
            ContextRingButton(
                snapshot: snapshot,
                compactState: viewModel.contextCompactState,
                action: onOpen
            )
            .popover(isPresented: $isPresented, arrowEdge: .bottom) {
                ComposerContextPanel(
                    snapshot: snapshot,
                    jevRunSummary: jevSummaryRunId.map { IOSJevMetricsStore.runSummary(runId: $0) }
                )
                .presentationCompactAdaptation(.popover)
                .presentationCornerRadius(16)
            }
        } else {
            // Preserve the exact 44x44 dock footprint while hidden without eagerly computing
            // full-conversation token occupancy on the main thread during initial mount.
            Color.clear
                .frame(width: 44, height: 44)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}

/// High-frequency live execution summary fields isolated from `ChatView`'s `@State var chatListSummary`.
/// Mutating tool steps, open reasoning, or awaiting-chunk status only invalidates the narrow timeline
/// activity consumer inside `ChatTimelineSignalHost` instead of re-evaluating the entire `ChatView` root.
@Observable
@MainActor
final class ChatLiveSummaryState {
    var awaitingFirstAssistantChunk = false
    var lastAssistantHasOpenReasoning = false
    var activeToolStep: ChatToolStepModel?
    var activeAvatarToolSlot: AmberPersonaMotionSlot?
    var failedToolStep: ChatToolStepModel?
    var browserTaskTitleCandidate: String?
    var inChatActiveTaskCount = 0
    var inChatNeedsAttentionCount = 0

    func update(
        awaitingFirstAssistantChunk: Bool,
        lastAssistantHasOpenReasoning: Bool,
        activeToolStep: ChatToolStepModel?,
        activeAvatarToolSlot: AmberPersonaMotionSlot? = nil,
        failedToolStep: ChatToolStepModel?,
        browserTaskTitleCandidate: String?,
        inChatActiveTaskCount: Int,
        inChatNeedsAttentionCount: Int
    ) {
        if self.awaitingFirstAssistantChunk != awaitingFirstAssistantChunk {
            self.awaitingFirstAssistantChunk = awaitingFirstAssistantChunk
        }
        if self.lastAssistantHasOpenReasoning != lastAssistantHasOpenReasoning {
            self.lastAssistantHasOpenReasoning = lastAssistantHasOpenReasoning
        }
        if !Self.sameToolStepSummary(self.activeToolStep, activeToolStep) {
            self.activeToolStep = activeToolStep
        }
        if self.activeAvatarToolSlot != activeAvatarToolSlot {
            self.activeAvatarToolSlot = activeAvatarToolSlot
        }
        if self.failedToolStep?.id != failedToolStep?.id {
            self.failedToolStep = failedToolStep
        }
        if self.browserTaskTitleCandidate != browserTaskTitleCandidate {
            self.browserTaskTitleCandidate = browserTaskTitleCandidate
        }
        if self.inChatActiveTaskCount != inChatActiveTaskCount {
            self.inChatActiveTaskCount = inChatActiveTaskCount
        }
        if self.inChatNeedsAttentionCount != inChatNeedsAttentionCount {
            self.inChatNeedsAttentionCount = inChatNeedsAttentionCount
        }
    }

    private static func sameToolStepSummary(_ lhs: ChatToolStepModel?, _ rhs: ChatToolStepModel?) -> Bool {
        lhs?.id == rhs?.id &&
            lhs?.title == rhs?.title &&
            lhs?.detail == rhs?.detail &&
            lhs?.state == rhs?.state &&
            lhs?.systemImage == rhs?.systemImage &&
            lhs?.visualKind == rhs?.visualKind &&
            lhs?.personaMotionSlot == rhs?.personaMotionSlot
    }
}

@Observable
@MainActor
final class ChatScrollToBottomState {
    var isVisible = false
    @ObservationIgnored private var pendingVisible: Bool?

    /// Coalesces updates triggered from `onScrollGeometryChange` onto the next
    /// main-queue turn so `@Observable` mutation never triggers a synchronous
    /// re-entrant ViewGraph flush inside SwiftUI's geometry callback.
    func setVisibleDeferred(_ visible: Bool) {
        pendingVisible = visible
        guard pendingVisible != isVisible else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, let target = self.pendingVisible else { return }
            self.pendingVisible = nil
            if self.isVisible != target {
                self.isVisible = target
            }
        }
    }

    func setVisibleImmediately(_ visible: Bool) {
        pendingVisible = nil
        if isVisible != visible {
            isVisible = visible
        }
    }
}

/// Isolated observable flag tracking whether the chat timeline is actively being dragged
/// or decelerating. Observed ONLY by the top-bar persona avatar leaf so scrolling pauses
/// GIF playback without invalidating `ChatView` or `ChatTopBarView`.
@Observable
@MainActor
final class ChatTimelineScrollActivityState {
    var isTimelineScrolling = false
    @ObservationIgnored private var pendingScrolling: Bool?
    @ObservationIgnored private var isScheduled = false

    func setScrolling(_ scrolling: Bool) {
        pendingScrolling = scrolling
        guard scrolling != isTimelineScrolling else { return }
        guard !isScheduled else { return }
        isScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.isScheduled = false
            guard let target = self.pendingScrolling else { return }
            self.pendingScrolling = nil
            if self.isTimelineScrolling != target {
                self.isTimelineScrolling = target
            }
        }
    }
}

/// Reference container passed from `ChatView` into the avatar leaf view so reading
/// `liveSummaryState`, `focusedActiveTask`, and `timelineScrollActivity` never invalidates `ChatView.body`.
struct ChatTopBarPersonaAvatarContext {
    let viewModel: ChatViewModel
    let liveSummaryState: ChatLiveSummaryState
    let showsTaskFailure: Bool
    let isPresentingRemoteScreenPeek: Bool
    let isWebBrowsing: Bool
    let timelineScrollActivity: ChatTimelineScrollActivityState
}

/// Reference container passed from `ChatView` into the top-bar trailing dock leaf so reading
/// `topBarDynamicSignals`, `viewModel.inputText`, and `MacGatewayStore` never invalidates `ChatView.body`.
struct ChatTopBarDynamicDockContext {
    let viewModel: ChatViewModel
    let topBarDynamicSignals: ChatTopBarDynamicSignalController
    let conversationActivityCenter: ConversationActivityCenter
    let isCloudHostActive: Bool
    let isWebMountTakeoverActive: Bool
    let webMountTakeoverOwnerRunID: String?
    let failureMessageID: String?
    let recoverableFailureReason: String?
}

struct ChatScrollToBottomOverlay: View {
    let state: ChatScrollToBottomState
    let hasMessages: Bool
    let sideRailActive: Bool
    let bottomPadding: CGFloat
    let onTap: () -> Void

    var body: some View {
        if hasMessages && !sideRailActive {
            let visible = state.isVisible
            VStack {
                Spacer()
                ChatScrollToBottomButton(action: onTap)
                    .padding(.bottom, bottomPadding)
                    .scaleEffect(visible ? 1 : 0.6)
                    .opacity(visible ? 1 : 0)
                    .allowsHitTesting(visible)
                    .accessibilityHidden(!visible)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .allowsHitTesting(visible)
        }
    }
}

/// Isolates high-frequency signal observers (`artifactUpdateSignal`, `runActivityRevision`)
/// from `ChatView.body` so tool results and status ticks do not re-evaluate the entire
/// root view tree (`ChatTopBarView`, `ChatViewComposer`, `AmberDuetChrome`, `NativeChatTimelineView`).
struct ChatViewSignalObservers: View {
    let viewModel: ChatViewModel
    let onArtifactSignal: (ChatMessageUpdateSignal) -> Void
    let onRunActivityChange: () -> Void

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .onChange(of: viewModel.artifactUpdateSignal, initial: true) { _, signal in
                onArtifactSignal(signal)
            }
            .onChange(of: viewModel.runActivityRevision) { _, _ in
                onRunActivityChange()
            }
    }
}

struct ChatTimelineSignalHost<Content: View>: View {
    let viewModel: ChatViewModel
    let onSignalChange: (ChatMessageUpdateSignal) -> Void
    let content: (ChatMessageUpdateSignal) -> Content

    init(
        viewModel: ChatViewModel,
        onSignalChange: @escaping (ChatMessageUpdateSignal) -> Void,
        @ViewBuilder content: @escaping (ChatMessageUpdateSignal) -> Content
    ) {
        self.viewModel = viewModel
        self.onSignalChange = onSignalChange
        self.content = content
    }

    var body: some View {
        let signal = viewModel.timelineStructuralSignal
        content(signal)
            .onReceive(viewModel.timelineUpdates.signals, perform: onSignalChange)
    }
}

