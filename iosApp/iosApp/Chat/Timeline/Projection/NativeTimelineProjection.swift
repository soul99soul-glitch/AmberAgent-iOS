import Foundation
import Shared

enum NativeTimelineEntryKind: Equatable {
    case emptyState
    case configurationIssue(compact: Bool)
    case message
    case pendingAssistant
    case visionRecognition
    case contextMarker
    case bottomAnchor
}

enum ChatAssistantTurnTrailingSignal: Equatable {
    case none
    case tool
    case thinking
    case replyText
}

/// Thread-safe, weak-verified cache of immutable `UIMessagePart.Tool` media/output facts.
/// Prevents O(tools × outputJSON) redundant bridging & JSON scans on completed historical
/// tools across repeated tool-dense updates and projection passes.
enum NativeTimelineToolFactsCache {
    struct Facts: Sendable {
        let toolCallId: String
        let toolName: String
        let isGenerateImage: Bool
        let isPhoneTool: Bool
        let isRenderTool: Bool
        let isMediaBearing: Bool
        let hasGenUISurface: Bool
        let hasDirectVideo: Bool
        let isAutomationScreenshotTool: Bool
        let isPendingApproval: Bool
        let outputCount: Int
        let outputIsEmpty: Bool
        let isExecuted: Bool
        let directImageCount: Int
        let hasAnyMetadata: Bool
        let renderToken: String
        let approvalAndMetadataSignature: Int
        let partHash: Int?
        let turnGroupHash: Int
        let metadataMutationEpoch: UInt64
    }

    private struct OutputRef {
        weak var part: UIMessagePart?
    }

    private struct Entry {
        let outputs: [OutputRef]
        weak var tool: UIMessagePart.Tool?
        let facts: Facts
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var cache: [ObjectIdentifier: Entry] = [:]
    nonisolated(unsafe) private static var order: [ObjectIdentifier] = []
    nonisolated(unsafe) private static var orderHead = 0
    nonisolated(unsafe) private static var lastEpoch: UInt64 = 0
    private static let maxEntries = 768

    static func clearMemoryCache() {
        lock.lock()
        lastEpoch &+= 1
        cache.removeAll(keepingCapacity: true)
        order.removeAll(keepingCapacity: true)
        orderHead = 0
        lock.unlock()
        ChatMessageProjector.clearMessageIDCache()
    }

    static func invalidate(_ tool: UIMessagePart.Tool) {
        let key = ObjectIdentifier(tool)
        lock.lock()
        if cache.removeValue(forKey: key) != nil {
            // Invalidation can repeatedly reinsert one tool while the cache stays below capacity.
            if let index = order[orderHead...].firstIndex(of: key) { order.remove(at: index) }
            lastEpoch &+= 1
        }
        lock.unlock()
    }

    /// Precomputes immutable `Facts` (including `partHash`) for newly arrived tools off the
    /// main thread so the main-actor projection hits hot cache (~1 µs) with zero JSON scanning.
    static func warm(_ tools: [UIMessagePart.Tool]) {
        guard !tools.isEmpty else { return }
        let currentMetadataEpoch = ChatPartMetadataEpoch.current()
        var uncached: [UIMessagePart.Tool] = []
        lock.lock()
        let effectiveEpoch = lastEpoch
        for tool in tools {
            let key = ObjectIdentifier(tool)
            if let existing = cache[key],
               existing.tool === tool,
               existing.facts.metadataMutationEpoch == currentMetadataEpoch,
               existing.facts.partHash != nil {
                continue
            }
            uncached.append(tool)
        }
        lock.unlock()
        guard !uncached.isEmpty else { return }
        var computedPairs: [(ObjectIdentifier, UIMessagePart.Tool, [UIMessagePart], Facts)] = []
        computedPairs.reserveCapacity(uncached.count)
        for tool in uncached {
            guard !Task.isCancelled else { return }
            let (outputs, computed) = computeFacts(
                for: tool,
                metadataEpoch: currentMetadataEpoch,
                includePartHash: true
            )
            computedPairs.append((ObjectIdentifier(tool), tool, outputs, computed))
        }
        lock.lock()
        if effectiveEpoch == lastEpoch {
            for (key, tool, outputs, computed) in computedPairs {
                storeLocked(key: key, tool: tool, outputs: outputs, facts: computed)
            }
        }
        lock.unlock()
    }

    static func warm(message: UIMessage) {
        let tools = message.parts.compactMap { $0 as? UIMessagePart.Tool }
        warm(tools)
    }

    static func warm(_ messages: [UIMessage]) {
        guard !messages.isEmpty else { return }
        var tools: [UIMessagePart.Tool] = []
        for message in messages where message.role == MessageRole.assistant {
            for part in message.parts {
                if let tool = part as? UIMessagePart.Tool {
                    tools.append(tool)
                }
            }
        }
        warm(tools)
    }

    /// Batch lookup that acquires the lock once for all cached tools in a message/turn,
    /// computing only uncached tools outside the lock.
    static func facts(for tools: [UIMessagePart.Tool]) -> [Facts] {
        guard !tools.isEmpty else { return [] }
        let currentMetadataEpoch = ChatPartMetadataEpoch.current()
        var results = [Facts?](repeating: nil, count: tools.count)
        var missingIndices: [Int] = []
        lock.lock()
        let effectiveEpoch = lastEpoch
        for (index, tool) in tools.enumerated() {
            let key = ObjectIdentifier(tool)
            if let existing = cache[key],
               existing.tool === tool,
               existing.facts.metadataMutationEpoch == currentMetadataEpoch {
                results[index] = existing.facts
            } else {
                missingIndices.append(index)
            }
        }
        lock.unlock()

        guard !missingIndices.isEmpty else {
            return results.compactMap { $0 }
        }

        var computedPairs: [(ObjectIdentifier, UIMessagePart.Tool, [UIMessagePart], Facts)] = []
        computedPairs.reserveCapacity(missingIndices.count)
        for index in missingIndices {
            let tool = tools[index]
            let (outputs, computed) = computeFacts(
                for: tool,
                metadataEpoch: currentMetadataEpoch,
                includePartHash: false
            )
            results[index] = computed
            computedPairs.append((ObjectIdentifier(tool), tool, outputs, computed))
        }

        lock.lock()
        if effectiveEpoch == lastEpoch {
            for (key, tool, outputs, computed) in computedPairs {
                storeLocked(key: key, tool: tool, outputs: outputs, facts: computed)
            }
        }
        lock.unlock()
        return results.compactMap { $0 }
    }

    // Reuse the KMP wrappers held by the previous message identity without retaining media.
    static func outputs(for tool: UIMessagePart.Tool) -> [UIMessagePart] {
        lock.lock()
        let entry = cache[ObjectIdentifier(tool)]
        lock.unlock()
        if let entry, entry.tool === tool {
            let outputs = entry.outputs.compactMap(\.part)
            if outputs.count == entry.outputs.count { return outputs }
        }
        return tool.output
    }

    static func facts(for tool: UIMessagePart.Tool) -> Facts {
        let key = ObjectIdentifier(tool)
        let currentMetadataEpoch = ChatPartMetadataEpoch.current()
        lock.lock()
        let effectiveEpoch = lastEpoch
        if let existing = cache[key],
           existing.tool === tool,
           existing.facts.metadataMutationEpoch == currentMetadataEpoch {
            let result = existing.facts
            lock.unlock()
            return result
        }
        lock.unlock()

        let (outputs, computed) = computeFacts(
            for: tool,
            metadataEpoch: currentMetadataEpoch,
            includePartHash: false
        )

        lock.lock()
        if effectiveEpoch == lastEpoch {
            storeLocked(key: key, tool: tool, outputs: outputs, facts: computed)
        }
        lock.unlock()
        return computed
    }

    /// Returns the cached `ChatPartSignature.hash(tool, exactText: true)`, precomputed off-main
    /// by `warm(_:)` or lazily computed once on demand for structural projection / content hashing.
    static func partHash(for tool: UIMessagePart.Tool) -> Int {
        let key = ObjectIdentifier(tool)
        let currentMetadataEpoch = ChatPartMetadataEpoch.current()
        lock.lock()
        let effectiveEpoch = lastEpoch
        if let existing = cache[key],
           existing.tool === tool,
           existing.facts.metadataMutationEpoch == currentMetadataEpoch,
           let cachedHash = existing.facts.partHash {
            lock.unlock()
            return cachedHash
        }
        lock.unlock()

        let (outputs, computed) = computeFacts(
            for: tool,
            metadataEpoch: currentMetadataEpoch,
            includePartHash: true
        )
        let resolved = computed.partHash ?? ChatPartSignature.hash(tool, exactText: true)
        lock.lock()
        if effectiveEpoch == lastEpoch {
            storeLocked(key: key, tool: tool, outputs: outputs, facts: computed)
        }
        lock.unlock()
        return resolved
    }

    private static func storeLocked(
        key: ObjectIdentifier,
        tool: UIMessagePart.Tool,
        outputs: [UIMessagePart],
        facts: Facts
    ) {
        if cache[key] == nil {
            order.append(key)
        }
        cache[key] = Entry(outputs: outputs.map { OutputRef(part: $0) }, tool: tool, facts: facts)
        if cache.count > maxEntries {
            while cache.count > maxEntries, orderHead < order.count {
                let evicted = order[orderHead]
                orderHead += 1
                if evicted != key {
                    cache.removeValue(forKey: evicted)
                }
            }
            if orderHead >= maxEntries {
                order.removeFirst(orderHead)
                orderHead = 0
            }
        }
    }

    private static func computeFacts(
        for tool: UIMessagePart.Tool,
        metadataEpoch: UInt64,
        includePartHash: Bool
    ) -> ([UIMessagePart], Facts) {
        let toolCallId = tool.toolCallId
        let toolName = tool.toolName
        let outputs = tool.output
        let outputCount = outputs.count
        let outputIsEmpty = outputCount == 0
        let isExecuted = tool.isExecuted
        let approvalState = tool.approvalState
        let isPendingApproval = approvalState is ToolApprovalState.Pending
        let toolMetadata = tool.metadata
        let isGenerateImage = toolName == "generate_image"
        let isPhoneTool = ChatPhoneToolGrouping.isPhoneTool(toolName)
        let isRenderTool = toolName == GenUINativeSurface.renderNativeToolName

        var directImageCount = 0
        var hasDirectVideo = false
        var hasGenUISurface = false
        var hasImageMetadata = false
        var hasAnyMetadata = toolMetadata != nil

        var approvalSignature = Hasher()
        ChatPartSignature.combineApproval(approvalState, into: &approvalSignature)
        ChatPartSignature.combineMetadata(toolMetadata, into: &approvalSignature)

        for item in outputs {
            if item is UIMessagePart.Image {
                directImageCount += 1
            } else if item is UIMessagePart.Video {
                hasDirectVideo = true
            }
            let itemMeta = item.metadata
            if let itemMeta {
                hasAnyMetadata = true
                ChatPartSignature.combineMetadata(itemMeta, into: &approvalSignature)
                if !hasGenUISurface,
                   let textPart = item as? UIMessagePart.Text,
                   itemMeta[GenUINativeSurface.metadataKey] != nil,
                   let raw = IosToolOutputJsonBridge.shared.metadataRawJson(
                       part: textPart,
                       key: GenUINativeSurface.metadataKey
                   ),
                   !raw.isEmpty {
                    hasGenUISurface = true
                }
                if !hasImageMetadata,
                   directImageCount == 0,
                   itemMeta["app.amber.media.images"] != nil,
                   !ChatMediaItem.toolImages([item]).isEmpty {
                    hasImageMetadata = true
                }
            } else {
                ChatPartSignature.combineMetadata(nil, into: &approvalSignature)
            }
            if let nestedTool = item as? UIMessagePart.Tool {
                let nestedMeta = ChatMessageContentIdentity.metadata(in: nestedTool.output)
                for meta in nestedMeta {
                    if meta != nil { hasAnyMetadata = true }
                    ChatPartSignature.combineMetadata(meta, into: &approvalSignature)
                }
            }
        }

        let mediaBearing = isGenerateImage
            || (isRenderTool && outputIsEmpty)
            || hasGenUISurface
            || directImageCount > 0
            || hasDirectVideo
            || hasImageMetadata
        // With `allowDiskLookup == false`, `isAutomationScreenshotTool` can only return true
        // when the tool contains at least one direct `UIMessagePart.Image`.
        let autoShot = directImageCount > 0
            ? ChatAutomationScreenshotGrouping.isAutomationScreenshotTool(tool, allowDiskLookup: false)
            : false
        let renderToken = ChatTimelinePlanner.toolRenderToken(
            toolCallId: toolCallId,
            toolName: toolName,
            isExecuted: isExecuted,
            outputs: outputs
        )
        let approvalAndMetadataSignature = approvalSignature.finalize()

        let partHash: Int?
        if includePartHash {
            var partHasher = Hasher()
            ChatPartSignature.combineTool(
                tool,
                toolCallId: toolCallId,
                toolName: toolName,
                approvalState: approvalState,
                outputs: outputs,
                toolMetadata: toolMetadata,
                into: &partHasher
            )
            partHash = partHasher.finalize()
        } else {
            partHash = nil
        }

        var turnHasher = Hasher()
        turnHasher.combine(toolCallId)
        turnHasher.combine(outputCount)
        turnHasher.combine(renderToken)
        turnHasher.combine(approvalAndMetadataSignature)
        let turnGroupHash = turnHasher.finalize()

        let computed = Facts(
            toolCallId: toolCallId,
            toolName: toolName,
            isGenerateImage: isGenerateImage,
            isPhoneTool: isPhoneTool,
            isRenderTool: isRenderTool,
            isMediaBearing: mediaBearing,
            hasGenUISurface: hasGenUISurface,
            hasDirectVideo: hasDirectVideo,
            isAutomationScreenshotTool: autoShot,
            isPendingApproval: isPendingApproval,
            outputCount: outputCount,
            outputIsEmpty: outputIsEmpty,
            isExecuted: isExecuted,
            directImageCount: directImageCount,
            hasAnyMetadata: hasAnyMetadata,
            renderToken: renderToken,
            approvalAndMetadataSignature: approvalAndMetadataSignature,
            partHash: partHash,
            turnGroupHash: turnGroupHash,
            metadataMutationEpoch: metadataEpoch
        )
        return (outputs, computed)
    }
}

struct ExecutionCardSnapshot: Equatable {
    let surface: GenUINativeSurface
    let digest: Int

    init?(raw: String, messageID: String) {
        guard let surface = ScheduledCardTemplate.snapshot(raw, messageID: messageID) else { return nil }
        self.surface = surface
        digest = raw.hashValue
    }
}

struct NativeTimelineMessageFacts {
    let identity: ChatMessageContentIdentity
    let displayTexts: [Int: String]
    let hasPreparedDisplayTexts: Bool
    let messageId: String
    let createdAtDate: Date?
    var parts: [UIMessagePart] { identity.cachedParts }
    let rawRole: MessageRole
    let isVisibleInTimeline: Bool
    let isSubAgentResult: Bool
    let mailboxSender: String?
    let mailboxPixelNickname: String?
    let mailboxReportReference: IOSSubAgentOutputProjection.ReportReference?
    let voiceCallCard: VoiceCallSummaryCardModel?
    let crossDeviceCard: CrossDeviceCard?
    let executionCard: ChatExecutionCardPayload?
    let executionSnapshot: ExecutionCardSnapshot?
    let executionCardConclusionText: String?
    let botRelayCard: ChatBotRelayCardModel?
    var isVoiceCallSummaryCard: Bool { voiceCallCard != nil }
    let effectiveRole: MessageRole
    // An empty label belongs to the local assistant. nil in the grouping pass means no prior heading.
    let assistantSource: String
    let remoteResultKey: String?
    let isGlobalStatusOnly: Bool
    let contentObservesGenerationState: Bool
    let contentHasVisibleBodyText: Bool
    private let storedPartTokensBody: String?
    var partTokensBody: String {
        if let storedPartTokensBody { return storedPartTokensBody }
        guard isVisibleInTimeline else { return "" }
        return ChatTimelinePlanner.partTokensBody(for: parts)
    }
    let phoneMembership: ChatPhoneToolGrouping.Membership
    let phoneTools: [UIMessagePart.Tool]
    let automationScreenshotMembership: ChatAutomationScreenshotGrouping.Membership
    let turnToolParts: [UIMessagePart.Tool]
    let hasPendingTurnTool: Bool
    let hasRenderableReasoning: Bool
    let containsVisibleText: Bool
    let isTurnCollapsible: Bool
    let canHostTurnProgress: Bool
    let trailingTurnSignal: ChatAssistantTurnTrailingSignal

    init(message: UIMessage, index: Int? = nil) {
        let identity = ChatMessageContentIdentity(message, index: index)
        self.init(message: message, identity: identity)
    }

    init(
        message: UIMessage,
        identity: ChatMessageContentIdentity,
        displayTexts: [Int: String]? = nil,
        reusingFrom previous: NativeTimelineMessageFacts? = nil,
        computePartTokens: Bool = true
    ) {
        self.identity = identity
        self.hasPreparedDisplayTexts = displayTexts != nil
        let parts = identity.cachedParts
        self.displayTexts = displayTexts ?? IOSSubAgentOutputProjection.unpreparedDisplayTexts(
            in: message,
            cachedParts: parts,
            hasTopLevelTextMetadata: identity.hasNonNilTopLevelTextMetadata
        )
        let resolvedMessageId = identity.messageId
        self.messageId = resolvedMessageId
        if let previous, previous.messageId == resolvedMessageId {
            self.createdAtDate = previous.createdAtDate
        } else {
            self.createdAtDate = ChatContextSnapshot.date(from: message.createdAt)
        }
        let rawRole = message.role
        self.rawRole = rawRole
        let protocolOnly = rawRole == .assistant &&
            IOSSubAgentOutputProjection.isDSMLOnly(parts, projected: self.displayTexts) && message.annotations.isEmpty
        let hasTextMetadata = identity.hasNonNilTopLevelTextMetadata
        if hasTextMetadata {
            self.assistantSource = rawRole == .assistant ? (ChatCrossDeviceAttributionMetadata.sourceLabel(for: message) ?? "") : ""
            self.remoteResultKey = self.assistantSource.isEmpty ? nil : ChatCrossDeviceAttributionMetadata.dedupeKey(for: message)
            let mailboxKind: String? = rawRole == MessageRole.user
                ? IosMailboxMessageBridge.shared.kind(message: message)
                : nil
            let isVoiceCallTranscript = ChatMessageProjector.isVoiceCallTranscript(message)
            let isVoiceDelegationTrigger = rawRole == MessageRole.user
                && ChatMessageProjector.isVoiceDelegationTrigger(message)
            let visible = !isVoiceCallTranscript
                && (rawRole != MessageRole.user || (mailboxKind != "MESSAGE" && !isVoiceDelegationTrigger))
            let subAgentResult = rawRole == MessageRole.user && mailboxKind == "FINAL_ANSWER"
            let effectiveRole = subAgentResult ? MessageRole.assistant : rawRole

            self.isSubAgentResult = subAgentResult
            if subAgentResult {
                self.mailboxSender = IosMailboxMessageBridge.shared.sender(message: message)
                self.mailboxPixelNickname = IOSSubAgentOutputProjection.mailboxPixelNickname(in: message, cachedParts: parts)
                self.mailboxReportReference = IOSSubAgentOutputProjection.mailboxReportReference(in: message, cachedParts: parts)
            } else {
                self.mailboxSender = nil
                self.mailboxPixelNickname = nil
                self.mailboxReportReference = nil
            }
            self.voiceCallCard = ChatVoiceCallMetadata.summaryCard(for: message)
            self.crossDeviceCard = ChatCrossDeviceCardMetadata.card(for: message)
            let decodedExecutionCard = rawRole == MessageRole.assistant
                ? ChatExecutionCardMetadata.decode(from: message, parts: parts)
                : nil
            self.executionCard = decodedExecutionCard
            if let card = decodedExecutionCard, ["completed","triggered"].contains(card.status),
               let part = parts.compactMap({ $0 as? UIMessagePart.Text }).first,
               let raw = IOSGenUIWave2Runtime.textSurfaceJSON(in: part) {
                self.executionSnapshot = ExecutionCardSnapshot(raw: raw, messageID: message.id.toHexDashString())
            } else {
                self.executionSnapshot = nil
            }
            self.isVisibleInTimeline = visible && (!protocolOnly || voiceCallCard != nil ||
                crossDeviceCard != nil || decodedExecutionCard != nil)
            self.executionCardConclusionText = decodedExecutionCard != nil ? message.plainDisplayText() : nil
            self.botRelayCard = rawRole == MessageRole.user
                ? ChatBotRelayCardModel.decode(from: message, parts: parts)
                : nil
            self.effectiveRole = effectiveRole
        } else {
            self.assistantSource = ""
            self.remoteResultKey = nil
            self.isVisibleInTimeline = !protocolOnly
            self.isSubAgentResult = false
            self.mailboxSender = nil
            self.mailboxPixelNickname = nil
            self.mailboxReportReference = nil
            self.voiceCallCard = nil
            self.crossDeviceCard = nil
            self.executionCard = nil
            self.executionSnapshot = nil
            self.executionCardConclusionText = nil
            self.botRelayCard = nil
            self.effectiveRole = rawRole
        }
        let visible = self.isVisibleInTimeline
        let subAgentResult = self.isSubAgentResult
        let effectiveRole = self.effectiveRole
        let annotationsEmpty = message.annotations.isEmpty

        var observesGen = false
        var visibleText = false
        var renderableReasoning = false
        var allStatusOnlyParts = true
        var allCollapsibleParts = annotationsEmpty
        var phoneEligible = rawRole == MessageRole.assistant && annotationsEmpty
        var hasPhoneTool = false
        var phoneTools: [UIMessagePart.Tool] = []
        var screenshotEligible = rawRole == MessageRole.assistant && annotationsEmpty && !subAgentResult
        var collectedScreenshots: [ChatMediaItem] = []
        var turnTools: [UIMessagePart.Tool] = []
        var hasPendingTool = false
        var trailingSignal: ChatAssistantTurnTrailingSignal = .none
        var partTokens: [String] = []
        let buildPartTokens = visible && computePartTokens
        if buildPartTokens {
            partTokens.reserveCapacity(parts.count)
        }

        // Batch-resolve all tool facts under a single lock acquisition.
        var orderedTools: [UIMessagePart.Tool] = []
        for part in parts {
            if let tool = part as? UIMessagePart.Tool {
                orderedTools.append(tool)
            }
        }
        let batchedToolFacts = orderedTools.isEmpty ? [] : NativeTimelineToolFactsCache.facts(for: orderedTools)
        var toolFactsCursor = 0

        for (partIndex, part) in parts.enumerated() {
            switch part {
            case let text as UIMessagePart.Text:
                let raw = text.text
                if buildPartTokens {
                    partTokens.append("text:\(raw.utf16.count):\(String(raw.suffix(16)))")
                }
                let visibleTextSource = rawRole == .assistant ? (self.displayTexts[partIndex] ?? raw) : raw
                if visibleTextSource.contains(where: { !$0.isWhitespace }) {
                    screenshotEligible = false
                    visibleText = true
                    phoneEligible = false
                    allCollapsibleParts = false
                    trailingSignal = .replyText
                    allStatusOnlyParts = false
                }
            case let reasoning as UIMessagePart.Reasoning:
                if buildPartTokens {
                    partTokens.append("reasoning:\(reasoning.reasoning.utf16.count):\(reasoning.finishedAt != nil)")
                }
                if !ReasoningMetadataKt.isEmptyProtocolReasoning(reasoning: reasoning) {
                    renderableReasoning = true
                    trailingSignal = .thinking
                }
            case let tool as UIMessagePart.Tool:
                turnTools.append(tool)
                let toolFacts = batchedToolFacts[toolFactsCursor]
                toolFactsCursor += 1
                if buildPartTokens {
                    partTokens.append(toolFacts.renderToken)
                }
                if toolFacts.outputIsEmpty {
                    hasPendingTool = true
                }
                if toolFacts.isGenerateImage {
                    observesGen = true
                }
                let mediaBearing = toolFacts.isMediaBearing
                if mediaBearing {
                    allStatusOnlyParts = false
                    allCollapsibleParts = false
                }
                if screenshotEligible {
                    if toolFacts.isAutomationScreenshotTool {
                        let shots = ChatAutomationScreenshotGrouping.screenshotItems(
                            for: tool,
                            messageID: resolvedMessageId,
                            allowDiskLookup: false
                        )
                        if !shots.isEmpty {
                            collectedScreenshots.append(contentsOf: shots)
                        }
                    } else if mediaBearing {
                        screenshotEligible = false
                    }
                }
                if toolFacts.isPhoneTool {
                    hasPhoneTool = true
                    if phoneEligible {
                        phoneTools.append(tool)
                    }
                } else {
                    phoneEligible = false
                }
                trailingSignal = .tool
            case is UIMessagePart.MiniApp:
                if buildPartTokens {
                    partTokens.append(ChatTimelinePlanner.partTokensBody(for: [part]))
                }
                observesGen = true
                allStatusOnlyParts = false
                allCollapsibleParts = false
                phoneEligible = false
                screenshotEligible = false
            default:
                if buildPartTokens {
                    partTokens.append(ChatTimelinePlanner.partTokensBody(for: [part]))
                }
                allStatusOnlyParts = false
                allCollapsibleParts = false
                phoneEligible = false
                screenshotEligible = false
            }
        }

        let isQueuedPlaceholder = parts.count == 1 &&
            (parts.first as? UIMessagePart.Text)?.text == ChatViewModel.queuedTaskPlaceholderText
        self.isGlobalStatusOnly = rawRole == MessageRole.assistant && annotationsEmpty &&
            (isQueuedPlaceholder || allStatusOnlyParts)
        self.contentObservesGenerationState = observesGen
        self.contentHasVisibleBodyText = effectiveRole != MessageRole.user && visibleText
        self.storedPartTokensBody = buildPartTokens ? partTokens.joined(separator: "|") : (visible ? nil : "")
        if phoneEligible {
            self.phoneMembership = hasPhoneTool ? .phone : .neutral
            self.phoneTools = hasPhoneTool ? phoneTools : []
        } else {
            self.phoneMembership = .breaking
            self.phoneTools = []
        }
        if screenshotEligible {
            self.automationScreenshotMembership = collectedScreenshots.isEmpty
                ? .neutral
                : .screenshots(collectedScreenshots)
        } else {
            self.automationScreenshotMembership = .breaking
        }
        self.turnToolParts = turnTools
        self.hasPendingTurnTool = hasPendingTool
        self.hasRenderableReasoning = renderableReasoning
        self.containsVisibleText = visibleText
        self.isTurnCollapsible = allCollapsibleParts
        self.canHostTurnProgress = !turnTools.isEmpty || (renderableReasoning && !visibleText)
        self.trailingTurnSignal = trailingSignal
    }
}

/// Shared, renderer-agnostic timeline projection for the future Native chat
/// timeline. This intentionally mirrors `ChatTimelinePlan` instead of inventing
/// a second message model, so the Native path starts from the same identity,
/// streaming-memory, pending-assistant, and bottom-anchor semantics as the
/// current SwiftUI/UICollectionView paths.
struct NativeTimelineEntry: Identifiable, Equatable {
    let id: String
    let kind: NativeTimelineEntryKind
    let messageId: String?
    let message: UIMessage?
    let role: MessageRole?
    var index: Int?
    let isLastMessage: Bool
    let isStreaming: Bool
    let hasEverStreamed: Bool
    let canAnimateInsertion: Bool
    let renderer: ChatTimelineRendererKind?
    let renderToken: String
    let variantInfo: NativeTimelineVariantInfo?
    let renderState: ChatRenderState?
    /// Base row digest, with the phone-group role folded in by `ChatPhoneToolGrouping`.
    var renderDigest: ChatRowDigest?

    var isAssistantContinuation: Bool = false
    var isGlobalStatusOnly: Bool = false
    var isCompactedHistory: Bool = false
    var compactState: ChatContextCompactState? = nil
    /// Phone automation step group this message belongs to (L1 projection).
    var phoneToolGroup: ChatPhoneToolGroupRole? = nil
    /// Assistant turn with non-phone tools this message belongs to (L1 projection).
    var assistantTurn: ChatAssistantTurnRole? = nil
    /// Continuous automation process screenshot batch this message belongs to (L1 projection).
    var automationScreenshotGroup: ChatAutomationScreenshotGroupRole? = nil
    /// Digest before the group role was folded in; lets regrouping stay idempotent.
    var baseRenderDigest: ChatRowDigest? = nil
    var isTaskLive: Bool = false
    var contentObservesGenerationState: Bool? = nil
    var contentHasVisibleBodyText: Bool? = nil
    var hasSettledVoiceReply = false
    var displayTexts: [Int: String] = [:]
    var mailboxSender: String? = nil
    var mailboxPixelNickname: String? = nil
    var mailboxReportReference: IOSSubAgentOutputProjection.ReportReference? = nil
    var voiceCallCard: VoiceCallSummaryCardModel?
    var crossDeviceCard: CrossDeviceCard? = nil
    var remoteResultKey: String? = nil
    var executionCard: ChatExecutionCardPayload? = nil
    var executionSnapshot: ExecutionCardSnapshot? = nil
    var executionCardConclusionText: String? = nil
    var botRelayCard: ChatBotRelayCardModel? = nil
    var createdAtDate: Date? = nil

    var isGenerating: Bool {
        isStreaming || isTaskLive
    }

    /// Completed prose doesn't consume the chat-wide generation flag. Only
    /// live rows and media with modify controls need that flag to refresh.
    var observesGenerationState: Bool {
        if isLastMessage || isTaskLive || isStreaming { return true }
        if let contentObservesGenerationState { return contentObservesGenerationState }
        return message?.parts.contains { part in
            if part is UIMessagePart.MiniApp { return true }
            return (part as? UIMessagePart.Tool)?.toolName == "generate_image"
        } ?? false
    }

    /// Task mode changes only the fallback generator on the conversation tail.
    /// Explicit live-task rows already own their generation state.
    var observesIndependentTaskMode: Bool { isLastMessage && !isTaskLive }

    /// Occupies no space; its group head stands in for it.
    var isCollapsedGroupMember: Bool {
        phoneToolGroup?.isCollapsedMember == true ||
            assistantTurn?.isCollapsedMember == true ||
            automationScreenshotGroup?.isCollapsedMember == true
    }

    var hasMultipleVariants: Bool {
        variantInfo?.hasMultipleVariants == true
    }

    var renderHasEverStreamed: Bool {
        renderState?.hasEverStreamed ?? hasEverStreamed
    }

    /// 正文非空时，实时流式模式让位给正文。分段模式下仍可能有未提交的后续气泡。
    var hasVisibleBodyText: Bool {
        if let contentHasVisibleBodyText { return contentHasVisibleBodyText }
        guard role != MessageRole.user, let message else { return false }
        return message.parts.contains { part in
            (part as? UIMessagePart.Text)?.text.contains { !$0.isWhitespace } == true
        }
    }

    @MainActor
    var isAwaitingSegmentedFirstBlock: Bool {
        guard role == MessageRole.assistant,
              !isGlobalStatusOnly,
              isLastMessage,
              liveMarkdownRenderingEnabled,
              IOSChatRenderPreferences.shared.isSegmentedReplyDelivery,
              let message else {
            return false
        }
        let isActiveSegmentedTurn = isGenerating
            || (hasEverStreamed
                && ChatSegmentedBubbleReadiness.shared.isSegmentedPacingActive(messageID: messageId)
                && hasVisibleBodyText)
        guard isActiveSegmentedTurn else {
            return false
        }
        let parts = ChatPreparedMessageIdentityCache.shared.existingIdentity(for: message)?.cachedParts ?? message.parts
        let hasNonTextVisiblePart = parts.contains { part in
            if part is UIMessagePart.Text || part is UIMessagePart.Reasoning { return false }
            if let tool = part as? UIMessagePart.Tool {
                return NativeTimelineToolFactsCache.facts(for: tool).isMediaBearing
            }
            return true
        }
        guard !hasNonTextVisiblePart else { return false }
        return !ChatSegmentedBubbleReadiness.shared.isReady(messageID: messageId)
    }

    var liveMarkdownRenderingEnabled: Bool {
        renderState?.liveRenderingEnabled ?? true
    }

    var frozenMarkdownSnapshot: String? {
        renderState?.frozenMarkdownSnapshot
    }
}

struct NativeTimelineProjection: Equatable {
    let entries: [NativeTimelineEntry]
    let latestRenderToken: String

    func messageEntry(for messageId: String) -> NativeTimelineEntry? {
        entries.first { $0.messageId == messageId }
    }
}

struct NativeTimelineVariantInfo: Equatable {
    let variantCount: Int
    let selectedIndex: Int

    var hasMultipleVariants: Bool {
        variantCount > 1
    }
}

enum NativeTimelineProjector {
    /// Returns true only when `boundaries` includes at least one history-compacting
    /// boundary (non-Episode or non-empty `coveredMessageIds`). Episode dividers
    /// (`isEpisodeBoundary == true && coveredMessageIds.isEmpty`) never alter
    /// `isCompactedHistory` and keep all O(1) incremental/lazy projection paths active.
    static func hasCompactionBoundaries(_ boundaries: [ChatContextCompactBoundary]) -> Bool {
        boundaries.contains { !$0.isEpisodeBoundary || !$0.coveredMessageIds.isEmpty }
    }

    static func build(
        messages: [UIMessage],
        event: ChatEvent,
        configurationIssue: ChatConfigurationIssue? = nil,
        isGenerationActive: Bool = false,
        isLoading: Bool = false,
        isRecognizingImages: Bool = false,
        contextCompactState: ChatContextCompactState = .idle,
        contextCompactBoundaries: [ChatContextCompactBoundary] = [],
        viewportState: ChatViewportState = ChatViewportState(),
        displaySettingSignature: Int = 0,
        generativeUiSettingSignature: Int = 0,
        renderStateRevision: UInt64 = 0,
        reasoningLevelLabel: String? = nil,
        streamedMessageIDs: Set<String> = [],
        liveTaskTailIDs: Set<String> = [],
        renderStateStore: ChatRenderStateStore? = nil,
        includePendingAssistant: Bool? = nil,
        variantInfoProvider: (Int) -> IOSConversationStore.VariantInfo? = { _ in nil },
        contentHashProvider: (ChatMessageRowModel, Bool) -> Int = { _, _ in 0 },
        startIndex: Int = 0,
        expandedPhoneToolGroupIDs: Set<String> = [],
        factsByObjectID: [ObjectIdentifier: NativeTimelineMessageFacts]? = nil
    ) -> NativeTimelineProjection {
        // Standard Chat already owns waiting/thinking/search status in the top island.
        // Keep the timeline for real message content so completion never removes a
        // duplicate status row after the final text has settled.
        let shouldIncludePendingAssistant = includePendingAssistant ?? false
        func resolvedFacts(at index: Int) -> NativeTimelineMessageFacts {
            let message = messages[index]
            if let cached = factsByObjectID?[ObjectIdentifier(message)] {
                return cached
            }
            return NativeTimelineMessageFacts(message: message, index: index)
        }

        let lastMessageID = messages.isEmpty ? nil : resolvedFacts(at: messages.count - 1).messageId
        let eventForRows: ChatEvent = event == .assistantStreamDelta && !liveTaskTailIDs.isEmpty &&
            lastMessageID.map({ !liveTaskTailIDs.contains($0) }) == true ? .toolResultAppended : event

        var entries: [NativeTimelineEntry] = []
        if messages.isEmpty {
            if let configurationIssue {
                entries.append(
                    decorationEntry(
                        id: "configuration-issue-empty",
                        kind: .configurationIssue(compact: false),
                        renderToken: "configuration-empty-\(configurationIssue.title)-\(configurationIssue.message)"
                    )
                )
            } else {
                entries.append(decorationEntry(id: "empty-state", kind: .emptyState, renderToken: "empty"))
            }
            if shouldIncludePendingAssistant {
                entries.append(nativeEntry(for: .pendingAssistant(id: ChatTimelinePlanner.pendingAssistantID)))
            }
            entries.append(nativeEntry(for: .bottomAnchor(id: ChatTimelinePlanner.bottomAnchorID)))
            return NativeTimelineProjection(
                entries: entries,
                latestRenderToken: shouldIncludePendingAssistant ? "empty:pending" : "empty"
            )
        }

        let clampedStart = max(0, min(startIndex, messages.count))
        var localFactsByObjectID: [ObjectIdentifier: NativeTimelineMessageFacts] = factsByObjectID ?? [:]
        if factsByObjectID == nil {
            localFactsByObjectID.reserveCapacity(messages.count - clampedStart)
        }
        func facts(at index: Int) -> NativeTimelineMessageFacts {
            let message = messages[index]
            let key = ObjectIdentifier(message)
            if let cached = localFactsByObjectID[key] {
                return cached
            }
            let computed = NativeTimelineMessageFacts(message: message, index: index)
            localFactsByObjectID[key] = computed
            return computed
        }

        var lastVisibleIndex: Int?
        for index in messages.indices.reversed() {
            if facts(at: index).isVisibleInTimeline {
                lastVisibleIndex = index
                break
            }
        }

        if let configurationIssue {
            entries.append(
                decorationEntry(
                    id: "configuration-issue-compact",
                    kind: .configurationIssue(compact: true),
                    renderToken: "configuration-compact-\(configurationIssue.title)-\(configurationIssue.message)"
                )
            )
        }

        // Most conversations have no compaction markers (only optional Episode dividers).
        // Keep projection proportional to the loaded history window without bridging every
        // unloaded message ID unless a real compaction boundary requires `isCompactedHistory`.
        let compactedIds: Set<String>
        let boundariesByAnchor: [String: [ChatContextCompactBoundary]]
        if contextCompactBoundaries.isEmpty {
            compactedIds = []
            boundariesByAnchor = [:]
        } else if !Self.hasCompactionBoundaries(contextCompactBoundaries) {
            compactedIds = []
            boundariesByAnchor = Dictionary(grouping: contextCompactBoundaries, by: \.afterMessageId)
        } else {
            let existingIds = Set(messages.indices.map { facts(at: $0).messageId })
            let boundaries = contextCompactBoundaries.filter {
                $0.coveredMessageIds.isSubset(of: existingIds) && existingIds.contains($0.afterMessageId)
            }
            let anchors = Set(boundaries.filter { !$0.isEpisodeBoundary }.map(\.afterMessageId))
            let compactedEnd = anchors.isEmpty ? nil : messages.indices.last {
                anchors.contains(facts(at: $0).messageId)
            }
            compactedIds = Set((0 ..< (compactedEnd.map { $0 + 1 } ?? 0)).map { facts(at: $0).messageId })
            boundariesByAnchor = Dictionary(grouping: boundaries, by: \.afterMessageId)
        }

        var previousVisibleWasRawAssistant: Bool?
        var previousAssistantSource: String?
        var visibleMessageCount = 0

        for index in clampedStart ..< messages.count {
            let messageFacts = facts(at: index)
            guard messageFacts.isVisibleInTimeline else { continue }
            visibleMessageCount += 1

            if previousVisibleWasRawAssistant == nil {
                var foundPrevRawAssistant = false
                if index > 0 {
                    for prevIndex in (0 ..< index).reversed() {
                        let prevFacts = facts(at: prevIndex)
                        if prevFacts.isVisibleInTimeline {
                            foundPrevRawAssistant = prevFacts.rawRole == MessageRole.assistant
                            break
                        }
                    }
                }
                previousVisibleWasRawAssistant = foundPrevRawAssistant
                previousAssistantSource = previousAssistantSourceBefore(
                    index: index,
                    in: messages,
                    factsAt: facts
                )
            }

            let message = messages[index]
            let messageId = messageFacts.messageId
            let isResult = messageFacts.isSubAgentResult
            let isLast = index == lastVisibleIndex
            let isStreaming = eventForRows == .assistantStreamDelta && index == messages.count - 1 && messageFacts.rawRole == MessageRole.assistant
            let hasEverStreamed = !isResult && (isStreaming || streamedMessageIDs.contains(messageId))
            let canAnimateInsertion = (eventForRows == .toolResultAppended && isResult) ||
                (eventForRows == .userMessageAppended && isLast && messageFacts.rawRole == MessageRole.user && !isResult)
            let plannerContinuation = messageFacts.rawRole == MessageRole.assistant && (previousVisibleWasRawAssistant == true)

            let plannerRow = ChatMessageRowModel(
                rowId: messageId,
                messageId: messageId,
                message: message,
                role: messageFacts.effectiveRole,
                parts: messageFacts.parts,
                index: index,
                isLast: isLast,
                isStreaming: isStreaming,
                hasEverStreamed: hasEverStreamed,
                canAnimateInsertion: canAnimateInsertion,
                isAssistantContinuation: plannerContinuation
            )
            var chatEntry = ChatTimelinePlanner.messageEntry(
                for: plannerRow,
                partTokensBody: messageFacts.partTokensBody
            )
            previousVisibleWasRawAssistant = messageFacts.rawRole == MessageRole.assistant

            // The child card / voice call card owns its heading; the next main reply starts a new heading too.
            if messageFacts.isSubAgentResult || messageFacts.isVoiceCallSummaryCard {
                chatEntry.isAssistantContinuation = false
                previousAssistantSource = nil
            } else if chatEntry.role == MessageRole.assistant {
                chatEntry.isAssistantContinuation = previousAssistantSource == messageFacts.assistantSource
                if !messageFacts.isGlobalStatusOnly {
                    previousAssistantSource = messageFacts.assistantSource
                }
            } else {
                previousAssistantSource = nil
            }

            let resolvedVariant = resolvedVariantInfo(
                at: index,
                in: messages,
                isAssistantContinuation: chatEntry.isAssistantContinuation,
                variantInfoProvider: variantInfoProvider,
                factsAt: facts
            )
            var projected = nativeMessageEntry(
                for: chatEntry,
                parts: messageFacts.parts,
                facts: messageFacts,
                isGenerationActive: isGenerationActive,
                viewportState: viewportState,
                displaySettingSignature: displaySettingSignature,
                generativeUiSettingSignature: generativeUiSettingSignature,
                renderStateRevision: renderStateRevision,
                reasoningLevelLabel: reasoningLevelLabel,
                renderStateStore: renderStateStore,
                variantInfo: resolvedVariant,
                contentHashProvider: contentHashProvider,
                liveTaskTailIDs: liveTaskTailIDs
            )
            projected.isCompactedHistory = compactedIds.contains(messageId)
            entries.append(projected)

            for boundary in boundariesByAnchor[messageId] ?? [] {
                var marker = decorationEntry(
                    id: "context-compact-\(boundary.id)", kind: .contextMarker,
                    renderToken: "\(boundary.id)-\(boundary.state.summary)"
                )
                marker.compactState = boundary.state
                entries.append(marker)
            }
        }

        if shouldIncludePendingAssistant {
            entries.append(nativeEntry(for: .pendingAssistant(id: ChatTimelinePlanner.pendingAssistantID)))
        }
        appendTailDecorations(
            into: &entries,
            isRecognizingImages: isRecognizingImages,
            contextCompactState: contextCompactState
        )

        ChatPhoneToolGrouping.annotate(
            &entries,
            messages: messages,
            expandedGroupIDs: expandedPhoneToolGroupIDs,
            isGenerationActive: isGenerationActive,
            fromEntryIndex: 0,
            factsByObjectID: localFactsByObjectID
        )
        let latestRenderToken: String
        if let lastMessageEntry = entries.last(where: { $0.kind == .message }),
           let lastID = lastMessageEntry.messageId {
            latestRenderToken = "\(visibleMessageCount):\(lastID):\(lastMessageEntry.renderToken):\(shouldIncludePendingAssistant)"
        } else {
            latestRenderToken = shouldIncludePendingAssistant ? "empty:pending" : "empty"
        }
        return NativeTimelineProjection(
            entries: entries,
            latestRenderToken: latestRenderToken
        )
    }

    static func replacingStreamingTail(
        in previous: NativeTimelineProjection,
        messages: [UIMessage],
        event: ChatEvent,
        isGenerationActive: Bool,
        viewportState: ChatViewportState,
        displaySettingSignature: Int = 0,
        generativeUiSettingSignature: Int = 0,
        renderStateRevision: UInt64 = 0,
        reasoningLevelLabel: String? = nil,
        streamedMessageIDs: Set<String> = [],
        renderStateStore: ChatRenderStateStore? = nil,
        variantInfoProvider: (Int) -> IOSConversationStore.VariantInfo? = { _ in nil },
        contentHashProvider: (ChatMessageRowModel, Bool) -> Int = { _, _ in 0 },
        expandedPhoneToolGroupIDs: Set<String> = [],
        liveTaskTailIDs: Set<String> = [],
        factsByObjectID: [ObjectIdentifier: NativeTimelineMessageFacts]? = nil
    ) -> NativeTimelineProjection? {
        guard event == .assistantStreamDelta,
              let message = messages.last,
              message.role == MessageRole.assistant else { return nil }

        let tailFacts = factsByObjectID?[ObjectIdentifier(message)] ??
            NativeTimelineMessageFacts(message: message, index: messages.count - 1)
        guard tailFacts.isVisibleInTimeline else { return nil }
        let messageID = tailFacts.messageId
        guard liveTaskTailIDs.isEmpty || liveTaskTailIDs.contains(messageID) else { return nil }
        guard let entryIndex = previous.entries.lastIndex(where: { $0.messageId == messageID }) else {
            return nil
        }

        let row = ChatMessageRowModel(
            rowId: messageID,
            messageId: messageID,
            message: message,
            role: message.role,
            parts: tailFacts.parts,
            index: messages.count - 1,
            isLast: true,
            isStreaming: true,
            hasEverStreamed: true,
            canAnimateInsertion: false,
            isAssistantContinuation: previous.entries[entryIndex].isAssistantContinuation
        )
        let renderState = renderStateStore?.stateForRow(
            row,
            isLiveRenderingFarFromBottom: viewportState.liveRenderingFarFromBottom
        ) ?? ChatRenderState(
            rendererMode: viewportState.liveRenderingFarFromBottom ? .frozen : .streamingMarkdown,
            hasEverStreamed: true,
            liveRenderingEnabled: !viewportState.liveRenderingFarFromBottom,
            frozenMarkdownSnapshot: nil
        )
        let variantInfo = resolvedVariantInfo(
            at: row.index,
            in: messages,
            isAssistantContinuation: row.isAssistantContinuation,
            variantInfoProvider: variantInfoProvider,
            factsAt: { idx in
                let msg = messages[idx]
                return factsByObjectID?[ObjectIdentifier(msg)] ?? NativeTimelineMessageFacts(message: msg, index: idx)
            }
        )
        let contentHash = frozenStreamingContentHashIfNeeded(row: row, renderState: renderState) ??
            contentHashProvider(row, true)
        let digest = ChatRowDigests.digest(
            row: row,
            renderState: renderState,
            contentHash: contentHash,
            isGenerationActive: isGenerationActive,
            displaySettingSignature: displaySettingSignature,
            generativeUiSettingSignature: generativeUiSettingSignature,
            hasMultipleVariants: variantInfo?.hasMultipleVariants == true,
            reasoningLevelLabel: reasoningLevelLabel,
            renderStateRevision: renderStateRevision
        )

        let previousEntry = previous.entries[entryIndex]
        var entries = previous.entries
        entries[entryIndex] = NativeTimelineEntry(
            id: "message-\(messageID)",
            kind: .message,
            messageId: messageID,
            message: message,
            role: message.role,
            index: row.index,
            isLastMessage: true,
            isStreaming: true,
            hasEverStreamed: true,
            canAnimateInsertion: false,
            renderer: .streamingAssistantMarkdown,
            renderToken: streamingTailRenderToken(row: row, streamedMessageIDs: streamedMessageIDs),
            variantInfo: variantInfo,
            renderState: renderState,
            renderDigest: digest,
            isAssistantContinuation: row.isAssistantContinuation,
            isGlobalStatusOnly: tailFacts.isGlobalStatusOnly,
            isCompactedHistory: previousEntry.isCompactedHistory,
            isTaskLive: liveTaskTailIDs.contains(messageID),
            contentObservesGenerationState: tailFacts.contentObservesGenerationState,
            contentHasVisibleBodyText: tailFacts.contentHasVisibleBodyText,
            hasSettledVoiceReply: tailFacts.identity.hasVoiceClip && !tailFacts.hasPendingTurnTool,
            displayTexts: tailFacts.displayTexts,
            voiceCallCard: tailFacts.voiceCallCard,
            crossDeviceCard: tailFacts.crossDeviceCard,
            remoteResultKey: tailFacts.remoteResultKey,
            executionCard: tailFacts.executionCard,
            executionSnapshot: tailFacts.executionSnapshot,
            executionCardConclusionText: tailFacts.executionCardConclusionText,
            botRelayCard: tailFacts.botRelayCard,
            createdAtDate: tailFacts.createdAtDate
        )
        if ChatPhoneToolGrouping.tailMayAffectGroups(
            tail: message,
            tailFacts: tailFacts,
            previousRole: previousEntry.phoneToolGroup,
            previousTurnRole: previousEntry.assistantTurn,
            previousScreenshotRole: previousEntry.automationScreenshotGroup
        ) {
            let tailSplit = entries[..<entryIndex].lastIndex(where: {
                $0.kind == .message && $0.role == MessageRole.user
            }) ?? 0
            var updatedFacts = factsByObjectID
            updatedFacts?[ObjectIdentifier(message)] = tailFacts
            ChatPhoneToolGrouping.annotate(
                &entries,
                messages: messages,
                expandedGroupIDs: expandedPhoneToolGroupIDs,
                isGenerationActive: isGenerationActive,
                fromEntryIndex: tailSplit,
                factsByObjectID: updatedFacts
            )
        } else if previousEntry.phoneToolGroup != nil ||
            previousEntry.assistantTurn != nil ||
            previousEntry.automationScreenshotGroup != nil {
            entries[entryIndex].baseRenderDigest = digest
            entries[entryIndex].phoneToolGroup = previousEntry.phoneToolGroup
            entries[entryIndex].assistantTurn = previousEntry.assistantTurn
            entries[entryIndex].automationScreenshotGroup = previousEntry.automationScreenshotGroup
            entries[entryIndex].renderDigest = ChatPhoneToolGrouping.digest(
                base: digest,
                role: previousEntry.phoneToolGroup,
                turnRole: previousEntry.assistantTurn,
                screenshotRole: previousEntry.automationScreenshotGroup
            )
        }
        return NativeTimelineProjection(
            entries: entries,
            latestRenderToken: "\(messages.count):\(messageID):tail:\(row.parts.count):\(contentHash)"
        )
    }

    /// The cache verifies unchanged source shape before entering this path. Every
    /// changed loaded row is rebuilt through the same row/entry builders as a full
    /// projection, including non-tail tool backfills, structural fallbacks,
    /// generation completion flips, and mailbox result cards.
    static func replacingToolMessages(
        in previous: NativeTimelineProjection,
        messages: [UIMessage], event: ChatEvent, startIndex: Int, unchangedMessageIDs: Set<String>,
        isGenerationActive: Bool, previousIsGenerationActive: Bool? = nil,
        viewportState: ChatViewportState,
        displaySettingSignature: Int, generativeUiSettingSignature: Int,
        renderStateRevision: UInt64, reasoningLevelLabel: String?,
        streamedMessageIDs: Set<String>, renderStateStore: ChatRenderStateStore,
        variantInfoProvider: (Int) -> IOSConversationStore.VariantInfo?,
        contentHashProvider: (ChatMessageRowModel, Bool) -> Int,
        expandedPhoneToolGroupIDs: Set<String> = [],
        liveTaskTailIDs: Set<String> = [],
        factsByObjectID: [ObjectIdentifier: NativeTimelineMessageFacts]? = nil
    ) -> NativeTimelineProjection? {
        switch event {
        case .toolCallStarted, .toolResultAppended, .assistantStreamClosed,
             .assistantStreamDelta,
             .generationCompleted, .generationFailed, .generationCancelled,
             .generationHandedOffToBackground:
            break
        default:
            return nil
        }
        func resolvedFacts(at index: Int) -> NativeTimelineMessageFacts {
            let message = messages[index]
            return factsByObjectID?[ObjectIdentifier(message)] ??
                NativeTimelineMessageFacts(message: message, index: index)
        }
        // Mailbox visibility is metadata-driven; it can change without replacing
        // a UIMessage object. A new/removed visible row requires the full planner.
        let clampedStart = max(0, min(startIndex, messages.count))
        var visibleCount = 0
        var existingMessageIndicesMatch = true
        var entryCursor = 0
        let prevEntries = previous.entries
        var lastVisibleIndex: Int?
        for idx in clampedStart ..< messages.count {
            guard resolvedFacts(at: idx).isVisibleInTimeline else { continue }
            visibleCount += 1
            lastVisibleIndex = idx
            while entryCursor < prevEntries.count && prevEntries[entryCursor].index == nil {
                entryCursor += 1
            }
            guard entryCursor < prevEntries.count, prevEntries[entryCursor].index == idx else {
                existingMessageIndicesMatch = false
                break
            }
            entryCursor += 1
        }
        if existingMessageIndicesMatch {
            while entryCursor < prevEntries.count {
                if prevEntries[entryCursor].index != nil {
                    existingMessageIndicesMatch = false
                    break
                }
                entryCursor += 1
            }
        }
        guard existingMessageIndicesMatch else { return nil }
        if lastVisibleIndex == nil {
            for idx in messages.indices.reversed() {
                if resolvedFacts(at: idx).isVisibleInTimeline {
                    lastVisibleIndex = idx
                    break
                }
            }
        }
        let lastMessageID = messages.isEmpty ? nil : resolvedFacts(at: messages.count - 1).messageId
        let eventForRows: ChatEvent = event == .assistantStreamDelta && !liveTaskTailIDs.isEmpty &&
            lastMessageID.map({ !liveTaskTailIDs.contains($0) }) == true ? .toolResultAppended : event
        let generationActiveChanged = previousIsGenerationActive.map { $0 != isGenerationActive } ?? false

        var entries = prevEntries
        var previousVisibleWasRawAssistant: Bool?
        var minChangedEntryIndex: Int?
        var maxChangedEntryIndex: Int?
        for entryIndex in entries.indices {
            let old = entries[entryIndex]
            guard old.kind == .message, let index = old.index, let id = old.messageId else { continue }
            guard messages.indices.contains(index) else { return nil }
            let messageFacts = resolvedFacts(at: index)
            guard messageFacts.messageId == id else { return nil }

            if previousVisibleWasRawAssistant == nil {
                var foundPrevRawAssistant = false
                if index > 0 {
                    for prevIndex in (0 ..< index).reversed() {
                        let prevFacts = resolvedFacts(at: prevIndex)
                        if prevFacts.isVisibleInTimeline {
                            foundPrevRawAssistant = prevFacts.rawRole == MessageRole.assistant
                            break
                        }
                    }
                }
                previousVisibleWasRawAssistant = foundPrevRawAssistant
            }
            let plannerContinuation = messageFacts.rawRole == MessageRole.assistant && (previousVisibleWasRawAssistant == true)
            previousVisibleWasRawAssistant = messageFacts.rawRole == MessageRole.assistant

            if !unchangedMessageIDs.contains(id) {
                let source = old.message.flatMap { ChatCrossDeviceAttributionMetadata.sourceLabel(for: $0) } ?? ""
                guard source == messageFacts.assistantSource else { return nil }
                // A status-only backfill inside the same visible assistant chain leaves
                // the next row's header intact. A change at the head requires a rebuild.
                if old.isGlobalStatusOnly != messageFacts.isGlobalStatusOnly {
                    // A coalesced text delta can also advance the active render snapshot.
                    // Rebuild its full window when a historical row changes visibility.
                    guard event == .toolResultAppended, old.isAssistantContinuation, !old.hasMultipleVariants,
                          !messageFacts.isVoiceCallSummaryCard, !messageFacts.isSubAgentResult,
                          previousAssistantSourceBefore(index: index, in: messages, factsAt: resolvedFacts) == source
                    else { return nil }
                }
            }
            let isResult = messageFacts.isSubAgentResult
            let isLast = index == lastVisibleIndex
            let isStreaming = eventForRows == .assistantStreamDelta && index == messages.count - 1 && messageFacts.rawRole == MessageRole.assistant
            let hasEverStreamed = !isResult && (isStreaming || streamedMessageIDs.contains(id))
            let canAnimateInsertion = (eventForRows == .toolResultAppended && isResult)
            let isTaskLive = liveTaskTailIDs.contains(id)
            let generationFlipAffectsOld = generationActiveChanged && (
                old.observesGenerationState ||
                old.assistantTurn?.progress?.isLive == true ||
                old.assistantTurn?.progress?.hasPendingToolCall == true ||
                old.phoneToolGroup?.headSummary?.isLive == true
            )
            // The tail also owns renderer/terminal state even if its payload did
            // not change. Insertion flags and stream-close state must not linger.
            if unchangedMessageIDs.contains(id),
               !old.isLastMessage, !isLast,
               !old.isStreaming, !isStreaming,
               !old.canAnimateInsertion, !canAnimateInsertion,
               old.hasEverStreamed == hasEverStreamed,
               old.isTaskLive == isTaskLive,
               !generationFlipAffectsOld {
                continue
            }
            if minChangedEntryIndex == nil { minChangedEntryIndex = entryIndex }
            maxChangedEntryIndex = entryIndex
            let message = messages[index]
            let plannerRow = ChatMessageRowModel(
                rowId: id,
                messageId: id,
                message: message,
                role: messageFacts.effectiveRole,
                parts: messageFacts.parts,
                index: index,
                isLast: isLast,
                isStreaming: isStreaming,
                hasEverStreamed: hasEverStreamed,
                canAnimateInsertion: canAnimateInsertion,
                isAssistantContinuation: plannerContinuation
            )
            var chatEntry = ChatTimelinePlanner.messageEntry(
                for: plannerRow,
                partTokensBody: messageFacts.partTokensBody
            )
            chatEntry.isAssistantContinuation = old.isAssistantContinuation
            let resolvedVariant = resolvedVariantInfo(
                at: index,
                in: messages,
                isAssistantContinuation: chatEntry.isAssistantContinuation,
                variantInfoProvider: variantInfoProvider,
                factsAt: resolvedFacts
            )
            var entry = nativeMessageEntry(
                for: chatEntry,
                parts: messageFacts.parts,
                facts: messageFacts,
                isGenerationActive: isGenerationActive, viewportState: viewportState,
                displaySettingSignature: displaySettingSignature,
                generativeUiSettingSignature: generativeUiSettingSignature,
                renderStateRevision: renderStateRevision, reasoningLevelLabel: reasoningLevelLabel,
                renderStateStore: renderStateStore, variantInfo: resolvedVariant,
                contentHashProvider: contentHashProvider,
                liveTaskTailIDs: liveTaskTailIDs
            )
            entry.isCompactedHistory = old.isCompactedHistory
            entries[entryIndex] = entry
        }
        // Converge grouping annotation to only the turn range spanning changed entries,
        // so backfilled historical tools or tail updates never re-scan unrelated history.
        if let minChanged = minChangedEntryIndex, let maxChanged = maxChangedEntryIndex {
            let hasRelayScreenCards = entries.contains { entry in
                guard let card = entry.crossDeviceCard else { return false }
                return card.kind == .screen || CrossDeviceScreenRelay.legacyCardRelayID(card) != nil
            }
            let annotateStart: Int
            let annotateEnd: Int
            if hasRelayScreenCards {
                annotateStart = 0
                annotateEnd = entries.count
            } else {
                var startBound = 0
                if minChanged > 0 {
                    for cursor in stride(from: minChanged - 1, through: 0, by: -1) {
                        let e = entries[cursor]
                        if e.kind == .contextMarker || (e.kind == .message && e.role == MessageRole.user) {
                            startBound = cursor + 1
                            break
                        }
                    }
                }
                var endBound = entries.count
                if maxChanged + 1 < entries.count {
                    for cursor in (maxChanged + 1) ..< entries.count {
                        let e = entries[cursor]
                        if e.kind == .contextMarker || (e.kind == .message && e.role == MessageRole.user) {
                            endBound = cursor
                            break
                        }
                    }
                }
                annotateStart = startBound
                annotateEnd = endBound
            }
            ChatPhoneToolGrouping.annotate(
                &entries,
                messages: messages,
                expandedGroupIDs: expandedPhoneToolGroupIDs,
                isGenerationActive: isGenerationActive,
                fromEntryIndex: annotateStart,
                throughEntryIndex: annotateEnd,
                factsByObjectID: factsByObjectID
            )
        }
        let hasPending = entries.contains { $0.kind == .pendingAssistant }
        let latestToken = entries.last(where: { $0.kind == .message }).map {
            "\(visibleCount):\($0.messageId ?? ""):\($0.renderToken):\(hasPending)"
        } ?? previous.latestRenderToken
        return NativeTimelineProjection(entries: entries, latestRenderToken: latestToken)
    }

    static func projectingIncrementalTail(
        from previous: NativeTimelineProjection,
        splitEntryIndex: Int,
        splitMessageIndex: Int,
        commonUnchangedPrefixCount: Int,
        messages: [UIMessage],
        orderedFacts: [NativeTimelineMessageFacts?],
        factsByObjectID: [ObjectIdentifier: NativeTimelineMessageFacts],
        event: ChatEvent,
        isGenerationActive: Bool,
        isRecognizingImages: Bool,
        contextCompactState: ChatContextCompactState,
        episodeBoundariesByAnchor: [String: [ChatContextCompactBoundary]] = [:],
        viewportState: ChatViewportState,
        displaySettingSignature: Int,
        generativeUiSettingSignature: Int,
        renderStateRevision: UInt64,
        reasoningLevelLabel: String?,
        streamedMessageIDs: Set<String>,
        liveTaskTailIDs: Set<String>,
        renderStateStore: ChatRenderStateStore,
        includePendingAssistant: Bool? = nil,
        variantInfoProvider: (Int) -> IOSConversationStore.VariantInfo?,
        contentHashProvider: (ChatMessageRowModel, Bool) -> Int,
        expandedPhoneToolGroupIDs: Set<String>
    ) -> NativeTimelineProjection {
        let shouldIncludePendingAssistant = includePendingAssistant ?? false
        func resolvedFacts(at index: Int) -> NativeTimelineMessageFacts {
            if let existing = orderedFacts[index] {
                return existing
            }
            let message = messages[index]
            return factsByObjectID[ObjectIdentifier(message)] ?? NativeTimelineMessageFacts(message: message, index: index)
        }
        let lastMessageID = messages.isEmpty ? nil : resolvedFacts(at: messages.count - 1).messageId
        let eventForRows: ChatEvent = event == .assistantStreamDelta && !liveTaskTailIDs.isEmpty &&
            lastMessageID.map({ !liveTaskTailIDs.contains($0) }) == true ? .toolResultAppended : event

        var lastVisibleIndex: Int?
        for index in stride(from: messages.count - 1, through: 0, by: -1) {
            if resolvedFacts(at: index).isVisibleInTimeline {
                lastVisibleIndex = index
                break
            }
        }

        var oldEntriesByIndex: [Int: NativeTimelineEntry] = [:]
        for entry in previous.entries[splitEntryIndex...] where entry.kind == .message {
            if let index = entry.index {
                oldEntriesByIndex[index] = entry
            }
        }

        var entries = Array(previous.entries[0 ..< splitEntryIndex])
        entries.reserveCapacity(splitEntryIndex + (messages.count - splitMessageIndex) + 3)

        var visibleMessageCount = entries.reduce(0) { $0 + ($1.kind == .message ? 1 : 0) }
        // `splitMessageIndex` is guaranteed to be a visible raw `.user` (`!isSubAgentResult`)
        // message, so both continuation trackers deterministically reset at `splitMessageIndex`.
        var previousVisibleWasRawAssistant = false
        var previousAssistantSource: String?

        for index in splitMessageIndex ..< messages.count {
            let messageFacts = resolvedFacts(at: index)
            guard messageFacts.isVisibleInTimeline else { continue }
            visibleMessageCount += 1

            let message = messages[index]
            let messageId = messageFacts.messageId
            let isResult = messageFacts.isSubAgentResult
            let isLast = index == lastVisibleIndex
            let isStreaming = eventForRows == .assistantStreamDelta && index == messages.count - 1 && messageFacts.rawRole == MessageRole.assistant
            let hasEverStreamed = !isResult && (isStreaming || streamedMessageIDs.contains(messageId))
            let canAnimateInsertion = (eventForRows == .toolResultAppended && isResult) ||
                (eventForRows == .userMessageAppended && isLast && messageFacts.rawRole == MessageRole.user && !isResult)
            let plannerContinuation = messageFacts.rawRole == MessageRole.assistant && previousVisibleWasRawAssistant
            previousVisibleWasRawAssistant = messageFacts.rawRole == MessageRole.assistant

            let entryContinuation: Bool
            if messageFacts.isSubAgentResult || messageFacts.isVoiceCallSummaryCard {
                entryContinuation = false
                previousAssistantSource = nil
            } else if messageFacts.effectiveRole == MessageRole.assistant {
                entryContinuation = previousAssistantSource == messageFacts.assistantSource
                if !messageFacts.isGlobalStatusOnly {
                    previousAssistantSource = messageFacts.assistantSource
                }
            } else {
                entryContinuation = false
                previousAssistantSource = nil
            }

            if index < commonUnchangedPrefixCount,
               let old = oldEntriesByIndex[index],
               old.messageId == messageId,
               !old.isLastMessage,
               !isLast,
               !old.isStreaming,
               !isStreaming,
               !old.canAnimateInsertion,
               !canAnimateInsertion,
               old.hasEverStreamed == hasEverStreamed,
               old.isAssistantContinuation == entryContinuation,
               old.isTaskLive == liveTaskTailIDs.contains(messageId) {
                var reused = old
                reused.renderDigest = old.baseRenderDigest ?? old.renderDigest
                reused.baseRenderDigest = nil
                reused.phoneToolGroup = nil
                reused.assistantTurn = nil
                reused.automationScreenshotGroup = nil
                entries.append(reused)
                for boundary in episodeBoundariesByAnchor[messageId] ?? [] {
                    var marker = decorationEntry(
                        id: "context-compact-\(boundary.id)", kind: .contextMarker,
                        renderToken: "\(boundary.id)-\(boundary.state.summary)"
                    )
                    marker.compactState = boundary.state
                    entries.append(marker)
                }
                continue
            }

            let plannerRow = ChatMessageRowModel(
                rowId: messageId,
                messageId: messageId,
                message: message,
                role: messageFacts.effectiveRole,
                parts: messageFacts.parts,
                index: index,
                isLast: isLast,
                isStreaming: isStreaming,
                hasEverStreamed: hasEverStreamed,
                canAnimateInsertion: canAnimateInsertion,
                isAssistantContinuation: plannerContinuation
            )
            var chatEntry = ChatTimelinePlanner.messageEntry(
                for: plannerRow,
                partTokensBody: messageFacts.partTokensBody
            )
            chatEntry.isAssistantContinuation = entryContinuation

            let resolvedVariant = resolvedVariantInfo(
                at: index,
                in: messages,
                isAssistantContinuation: chatEntry.isAssistantContinuation,
                variantInfoProvider: variantInfoProvider,
                factsAt: resolvedFacts
            )
            let projected = nativeMessageEntry(
                for: chatEntry,
                parts: messageFacts.parts,
                facts: messageFacts,
                isGenerationActive: isGenerationActive,
                viewportState: viewportState,
                displaySettingSignature: displaySettingSignature,
                generativeUiSettingSignature: generativeUiSettingSignature,
                renderStateRevision: renderStateRevision,
                reasoningLevelLabel: reasoningLevelLabel,
                renderStateStore: renderStateStore,
                variantInfo: resolvedVariant,
                contentHashProvider: contentHashProvider,
                liveTaskTailIDs: liveTaskTailIDs
            )
            entries.append(projected)
            for boundary in episodeBoundariesByAnchor[messageId] ?? [] {
                var marker = decorationEntry(
                    id: "context-compact-\(boundary.id)", kind: .contextMarker,
                    renderToken: "\(boundary.id)-\(boundary.state.summary)"
                )
                marker.compactState = boundary.state
                entries.append(marker)
            }
        }

        if shouldIncludePendingAssistant {
            entries.append(nativeEntry(for: .pendingAssistant(id: ChatTimelinePlanner.pendingAssistantID)))
        }
        appendTailDecorations(
            into: &entries,
            isRecognizingImages: isRecognizingImages,
            contextCompactState: contextCompactState
        )

        ChatPhoneToolGrouping.annotate(
            &entries,
            messages: messages,
            expandedGroupIDs: expandedPhoneToolGroupIDs,
            isGenerationActive: isGenerationActive,
            fromEntryIndex: splitEntryIndex,
            factsByObjectID: factsByObjectID
        )

        let latestRenderToken: String
        if let lastMessageEntry = entries.last(where: { $0.kind == .message }),
           let lastID = lastMessageEntry.messageId {
            latestRenderToken = "\(visibleMessageCount):\(lastID):\(lastMessageEntry.renderToken):\(shouldIncludePendingAssistant)"
        } else {
            latestRenderToken = shouldIncludePendingAssistant ? "empty:pending" : "empty"
        }
        return NativeTimelineProjection(entries: entries, latestRenderToken: latestRenderToken)
    }

    /// Incrementally prepends newly revealed older messages `[startIndex ..< prependedCount + previousStartIndex)`
    /// onto an existing `previous` projection, shifting existing message entries' `index` and
    /// `renderDigest.presentation` by `+prependedCount` without re-hashing, re-decoding, or
    /// re-projecting untouched history.
    static func prependingHistory(
        from previous: NativeTimelineProjection,
        prependedCount: Int,
        previousStartIndex: Int,
        startIndex: Int,
        messages: [UIMessage],
        orderedFacts: [NativeTimelineMessageFacts?],
        factsByObjectID: [ObjectIdentifier: NativeTimelineMessageFacts],
        episodeBoundariesByAnchor: [String: [ChatContextCompactBoundary]],
        isGenerationActive: Bool,
        viewportState: ChatViewportState,
        displaySettingSignature: Int,
        generativeUiSettingSignature: Int,
        renderStateRevision: UInt64,
        reasoningLevelLabel: String?,
        streamedMessageIDs: Set<String>,
        liveTaskTailIDs: Set<String>,
        renderStateStore: ChatRenderStateStore,
        includePendingAssistant: Bool? = nil,
        variantInfoProvider: (Int) -> IOSConversationStore.VariantInfo?,
        contentHashProvider: (ChatMessageRowModel, Bool) -> Int,
        expandedPhoneToolGroupIDs: Set<String>
    ) -> NativeTimelineProjection? {
        guard prependedCount > 0 else { return nil }
        let clampedStart = max(0, min(startIndex, messages.count))
        let existingStartInNewMessages = prependedCount + max(0, previousStartIndex)
        guard clampedStart <= existingStartInNewMessages,
              existingStartInNewMessages <= messages.count else { return nil }

        // Keep any leading compact configuration notice ahead of prepended messages (matching `build`).
        let existingSliceStart: Int
        var entries: [NativeTimelineEntry] = []
        entries.reserveCapacity(previous.entries.count + (existingStartInNewMessages - clampedStart) + 4)
        if let first = previous.entries.first, case .configurationIssue = first.kind {
            entries.append(first)
            existingSliceStart = 1
        } else {
            existingSliceStart = 0
        }

        let existingTailSlice = previous.entries[existingSliceStart...]
        guard existingTailSlice.contains(where: { $0.kind == .message }) else {
            return nil
        }
        if existingTailSlice.contains(where: { $0.isStreaming || $0.canAnimateInsertion }) {
            return nil
        }

        func resolvedFacts(at index: Int) -> NativeTimelineMessageFacts {
            if index < orderedFacts.count, let existing = orderedFacts[index] {
                return existing
            }
            let message = messages[index]
            return factsByObjectID[ObjectIdentifier(message)] ?? NativeTimelineMessageFacts(message: message, index: index)
        }

        var previousVisibleWasRawAssistant: Bool?
        var previousAssistantSource: String?

        for index in clampedStart ..< existingStartInNewMessages {
            let messageFacts = resolvedFacts(at: index)
            guard messageFacts.isVisibleInTimeline else { continue }

            if previousVisibleWasRawAssistant == nil {
                var foundPrevRawAssistant = false
                if index > 0 {
                    for prevIndex in (0 ..< index).reversed() {
                        let prevFacts = resolvedFacts(at: prevIndex)
                        if prevFacts.isVisibleInTimeline {
                            foundPrevRawAssistant = prevFacts.rawRole == MessageRole.assistant
                            break
                        }
                    }
                }
                previousVisibleWasRawAssistant = foundPrevRawAssistant
                previousAssistantSource = previousAssistantSourceBefore(
                    index: index,
                    in: messages,
                    factsAt: resolvedFacts
                )
            }

            let message = messages[index]
            let messageId = messageFacts.messageId
            let isResult = messageFacts.isSubAgentResult
            let hasEverStreamed = !isResult && streamedMessageIDs.contains(messageId)
            let plannerContinuation = messageFacts.rawRole == MessageRole.assistant && (previousVisibleWasRawAssistant == true)
            previousVisibleWasRawAssistant = messageFacts.rawRole == MessageRole.assistant

            let entryContinuation: Bool
            if messageFacts.isSubAgentResult || messageFacts.isVoiceCallSummaryCard {
                entryContinuation = false
                previousAssistantSource = nil
            } else if messageFacts.effectiveRole == MessageRole.assistant {
                entryContinuation = previousAssistantSource == messageFacts.assistantSource
                if !messageFacts.isGlobalStatusOnly {
                    previousAssistantSource = messageFacts.assistantSource
                }
            } else {
                entryContinuation = false
                previousAssistantSource = nil
            }

            let plannerRow = ChatMessageRowModel(
                rowId: messageId,
                messageId: messageId,
                message: message,
                role: messageFacts.effectiveRole,
                parts: messageFacts.parts,
                index: index,
                isLast: false,
                isStreaming: false,
                hasEverStreamed: hasEverStreamed,
                canAnimateInsertion: false,
                isAssistantContinuation: plannerContinuation
            )
            var chatEntry = ChatTimelinePlanner.messageEntry(
                for: plannerRow,
                partTokensBody: messageFacts.partTokensBody
            )
            chatEntry.isAssistantContinuation = entryContinuation

            let resolvedVariant = resolvedVariantInfo(
                at: index,
                in: messages,
                isAssistantContinuation: chatEntry.isAssistantContinuation,
                variantInfoProvider: variantInfoProvider,
                factsAt: resolvedFacts
            )
            let projected = nativeMessageEntry(
                for: chatEntry,
                parts: messageFacts.parts,
                facts: messageFacts,
                isGenerationActive: isGenerationActive,
                viewportState: viewportState,
                displaySettingSignature: displaySettingSignature,
                generativeUiSettingSignature: generativeUiSettingSignature,
                renderStateRevision: renderStateRevision,
                reasoningLevelLabel: reasoningLevelLabel,
                renderStateStore: renderStateStore,
                variantInfo: resolvedVariant,
                contentHashProvider: contentHashProvider,
                liveTaskTailIDs: liveTaskTailIDs
            )
            entries.append(projected)

            for boundary in episodeBoundariesByAnchor[messageId] ?? [] {
                var marker = decorationEntry(
                    id: "context-compact-\(boundary.id)", kind: .contextMarker,
                    renderToken: "\(boundary.id)-\(boundary.state.summary)"
                )
                marker.compactState = boundary.state
                entries.append(marker)
            }
        }

        let existingInsertStart = entries.count
        var seamContinuationActive = previousAssistantSource != nil
        var seamPrevWasRawAssistant = previousVisibleWasRawAssistant == true

        for old in existingTailSlice {
            guard old.kind == .message, let oldIndex = old.index else {
                entries.append(old)
                continue
            }
            let shiftedIndex = oldIndex + prependedCount
            guard messages.indices.contains(shiftedIndex) else { return nil }

            if seamContinuationActive {
                let messageFacts = resolvedFacts(at: shiftedIndex)
                let expectedContinuation: Bool
                if messageFacts.isSubAgentResult || messageFacts.isVoiceCallSummaryCard {
                    expectedContinuation = false
                    seamContinuationActive = false
                } else if messageFacts.effectiveRole == MessageRole.assistant {
                    expectedContinuation = previousAssistantSource == messageFacts.assistantSource
                    if !messageFacts.isGlobalStatusOnly {
                        seamContinuationActive = false
                    }
                } else {
                    expectedContinuation = false
                    seamContinuationActive = false
                }
                let expectedPlannerContinuation = messageFacts.rawRole == MessageRole.assistant && seamPrevWasRawAssistant
                seamPrevWasRawAssistant = messageFacts.rawRole == MessageRole.assistant
                if old.isAssistantContinuation != expectedContinuation {
                    let message = messages[shiftedIndex]
                    let messageId = messageFacts.messageId
                    let plannerRow = ChatMessageRowModel(
                        rowId: messageId,
                        messageId: messageId,
                        message: message,
                        role: messageFacts.effectiveRole,
                        parts: messageFacts.parts,
                        index: shiftedIndex,
                        isLast: old.isLastMessage,
                        isStreaming: false,
                        hasEverStreamed: old.hasEverStreamed,
                        canAnimateInsertion: false,
                        isAssistantContinuation: expectedPlannerContinuation
                    )
                    var chatEntry = ChatTimelinePlanner.messageEntry(
                        for: plannerRow,
                        partTokensBody: messageFacts.partTokensBody
                    )
                    chatEntry.isAssistantContinuation = expectedContinuation
                    let resolvedVariant = resolvedVariantInfo(
                        at: shiftedIndex,
                        in: messages,
                        isAssistantContinuation: expectedContinuation,
                        variantInfoProvider: variantInfoProvider,
                        factsAt: resolvedFacts
                    )
                    var rebuilt = nativeMessageEntry(
                        for: chatEntry,
                        parts: messageFacts.parts,
                        facts: messageFacts,
                        isGenerationActive: isGenerationActive,
                        viewportState: viewportState,
                        displaySettingSignature: displaySettingSignature,
                        generativeUiSettingSignature: generativeUiSettingSignature,
                        renderStateRevision: renderStateRevision,
                        reasoningLevelLabel: reasoningLevelLabel,
                        renderStateStore: renderStateStore,
                        variantInfo: resolvedVariant,
                        contentHashProvider: contentHashProvider,
                        liveTaskTailIDs: liveTaskTailIDs
                    )
                    rebuilt.isCompactedHistory = old.isCompactedHistory
                    entries.append(rebuilt)
                    continue
                }
            }

            var shifted = old
            shifted.index = shiftedIndex
            var presentation = Hasher()
            presentation.combine(shiftedIndex)
            let shiftedPresentation = String(presentation.finalize())
            if let oldDigest = old.renderDigest {
                shifted.renderDigest = ChatRowDigest(layout: oldDigest.layout, presentation: shiftedPresentation)
            }
            if let oldBaseDigest = old.baseRenderDigest {
                shifted.baseRenderDigest = ChatRowDigest(layout: oldBaseDigest.layout, presentation: shiftedPresentation)
            }
            entries.append(shifted)
        }

        let hasRelayScreenCards = entries.contains { entry in
            guard let card = entry.crossDeviceCard else { return false }
            return card.kind == .screen || CrossDeviceScreenRelay.legacyCardRelayID(card) != nil
        }
        let annotateEnd: Int
        if hasRelayScreenCards {
            annotateEnd = entries.count
        } else {
            var seamEnd = entries.count
            for cursor in existingInsertStart ..< entries.count {
                let e = entries[cursor]
                if e.kind == .contextMarker || (e.kind == .message && e.role == MessageRole.user) {
                    seamEnd = cursor
                    break
                }
            }
            annotateEnd = seamEnd
        }
        for cursor in existingInsertStart ..< annotateEnd where entries[cursor].kind == .message {
            if let base = entries[cursor].baseRenderDigest {
                entries[cursor].renderDigest = base
            }
            entries[cursor].baseRenderDigest = nil
            entries[cursor].phoneToolGroup = nil
            entries[cursor].assistantTurn = nil
            entries[cursor].automationScreenshotGroup = nil
        }
        ChatPhoneToolGrouping.annotate(
            &entries,
            messages: messages,
            expandedGroupIDs: expandedPhoneToolGroupIDs,
            isGenerationActive: isGenerationActive,
            fromEntryIndex: 0,
            throughEntryIndex: annotateEnd,
            factsByObjectID: factsByObjectID
        )

        let shouldIncludePendingAssistant = includePendingAssistant ?? entries.contains { $0.kind == .pendingAssistant }
        let visibleMessageCount = entries.reduce(0) { $0 + ($1.kind == .message ? 1 : 0) }
        let latestRenderToken: String
        if let lastMessageEntry = entries.last(where: { $0.kind == .message }),
           let lastID = lastMessageEntry.messageId {
            latestRenderToken = "\(visibleMessageCount):\(lastID):\(lastMessageEntry.renderToken):\(shouldIncludePendingAssistant)"
        } else {
            latestRenderToken = shouldIncludePendingAssistant ? "empty:pending" : "empty"
        }
        return NativeTimelineProjection(entries: entries, latestRenderToken: latestRenderToken)
    }

    private static func appendTailDecorations(
        into entries: inout [NativeTimelineEntry],
        isRecognizingImages: Bool,
        contextCompactState: ChatContextCompactState
    ) {
        if isRecognizingImages {
            entries.append(
                decorationEntry(
                    id: "vision-recognition-indicator",
                    kind: .visionRecognition,
                    renderToken: "vision"
                )
            )
        }
        if contextCompactState.isVisible && contextCompactState.status != .completed {
            let contextID = "context-compact-\(String(describing: contextCompactState.status))-\(contextCompactState.updatedAt.timeIntervalSince1970)"
            entries.append(
                decorationEntry(
                    id: contextID,
                    kind: .contextMarker,
                    renderToken: "\(contextID)-\(contextCompactState.summary)"
                )
            )
        }
        entries.append(nativeEntry(for: .bottomAnchor(id: ChatTimelinePlanner.bottomAnchorID)))
    }

    /// Resolves whether a timeline message row owns a visible multi-variant branch point.
    ///
    /// When a multi-step assistant turn is regenerated/overwritten across positions, every
    /// continuation node in the chain (`isAssistantContinuation == true`) can inherit the same
    /// `(variantCount, selectedIndex)` signature (e.g. `2/2` on each process screenshot). Only
    /// the first visible node of that shared chain exposes the branch switcher; trailing
    /// continuations with the same signature suppress it so they do not repeat `2/2` or split
    /// automation screenshot batches. Independent branch points keep their switcher.
    static func resolvedVariantInfo(
        at index: Int,
        in messages: [UIMessage],
        isAssistantContinuation: Bool,
        variantInfoProvider: (Int) -> IOSConversationStore.VariantInfo?,
        factsAt: (Int) -> NativeTimelineMessageFacts
    ) -> NativeTimelineVariantInfo? {
        guard let raw = variantInfoProvider(index) else { return nil }
        let candidate = NativeTimelineVariantInfo(
            variantCount: raw.variantCount,
            selectedIndex: raw.selectedIndex
        )
        guard candidate.hasMultipleVariants, isAssistantContinuation else {
            return candidate
        }
        var cursor = index - 1
        while cursor >= 0 {
            let prevFacts = factsAt(cursor)
            if !prevFacts.isVisibleInTimeline {
                cursor -= 1
                continue
            }
            if prevFacts.isSubAgentResult || prevFacts.effectiveRole != MessageRole.assistant {
                break
            }
            if !prevFacts.isGlobalStatusOnly,
               let prevVariant = variantInfoProvider(cursor),
               prevVariant.variantCount == candidate.variantCount,
               prevVariant.selectedIndex == candidate.selectedIndex {
                return nil
            }
            cursor -= 1
        }
        return candidate
    }

    private static func nativeMessageEntry(
        for message: ChatTimelineMessageEntry,
        parts: [UIMessagePart],
        facts: NativeTimelineMessageFacts,
        isGenerationActive: Bool = false,
        viewportState: ChatViewportState = ChatViewportState(),
        displaySettingSignature: Int = 0,
        generativeUiSettingSignature: Int = 0,
        renderStateRevision: UInt64 = 0,
        reasoningLevelLabel: String? = nil,
        renderStateStore: ChatRenderStateStore? = nil,
        variantInfo: NativeTimelineVariantInfo? = nil,
        contentHashProvider: (ChatMessageRowModel, Bool) -> Int = { _, _ in 0 },
        liveTaskTailIDs: Set<String> = []
    ) -> NativeTimelineEntry {
        let row = ChatMessageRowModel(
            rowId: message.messageId,
            messageId: message.messageId,
            message: message.message,
            role: message.role,
            parts: parts,
            index: message.index,
            isLast: message.isLast,
            isStreaming: message.isStreaming,
            hasEverStreamed: message.hasEverStreamed,
            canAnimateInsertion: message.canAnimateInsertion,
            isAssistantContinuation: message.isAssistantContinuation
        )
        let isTaskLive = liveTaskTailIDs.contains(message.messageId)
        let renderState = renderStateStore?.stateForEntry(
            message,
            isLiveRenderingFarFromBottom: viewportState.liveRenderingFarFromBottom,
            isLiveTask: isTaskLive
        ) ?? renderState(for: message, viewportState: viewportState)
        let contentHash = frozenStreamingContentHashIfNeeded(row: row, renderState: renderState) ??
            contentHashProvider(row, row.isStreaming)
        let digest = ChatRowDigests.digest(
            row: row,
            renderState: renderState,
            contentHash: contentHash,
            isGenerationActive: isGenerationActive,
            displaySettingSignature: displaySettingSignature,
            generativeUiSettingSignature: generativeUiSettingSignature,
            hasMultipleVariants: variantInfo?.hasMultipleVariants == true,
            reasoningLevelLabel: reasoningLevelLabel,
            renderStateRevision: row.isLast && row.role == MessageRole.assistant && renderState.hasEverStreamed
                ? renderStateRevision : 0
        )
        return NativeTimelineEntry(
            id: message.id,
            kind: .message,
            messageId: message.messageId,
            message: message.message,
            role: message.role,
            index: message.index,
            isLastMessage: message.isLast,
            isStreaming: message.isStreaming,
            hasEverStreamed: message.hasEverStreamed,
            canAnimateInsertion: message.canAnimateInsertion,
            renderer: message.renderer,
            renderToken: message.renderToken,
            variantInfo: variantInfo,
            renderState: renderState,
            renderDigest: digest,
            isAssistantContinuation: row.isAssistantContinuation,
            isGlobalStatusOnly: facts.isGlobalStatusOnly,
            isTaskLive: isTaskLive,
            contentObservesGenerationState: facts.contentObservesGenerationState,
            contentHasVisibleBodyText: facts.contentHasVisibleBodyText,
            hasSettledVoiceReply: facts.identity.hasVoiceClip && !facts.hasPendingTurnTool,
            displayTexts: facts.displayTexts,
            mailboxSender: facts.mailboxSender,
            mailboxPixelNickname: facts.mailboxPixelNickname,
            mailboxReportReference: facts.mailboxReportReference,
            voiceCallCard: facts.voiceCallCard,
            crossDeviceCard: facts.crossDeviceCard,
            remoteResultKey: facts.remoteResultKey,
            executionCard: facts.executionCard,
            executionSnapshot: facts.executionSnapshot,
            executionCardConclusionText: facts.executionCardConclusionText,
            botRelayCard: facts.botRelayCard,
            createdAtDate: facts.createdAtDate
        )
    }

    private static func nativeEntry(
        for entry: ChatTimelineEntry,
        isGenerationActive: Bool = false,
        viewportState: ChatViewportState = ChatViewportState(),
        displaySettingSignature: Int = 0,
        generativeUiSettingSignature: Int = 0,
        renderStateRevision: UInt64 = 0,
        reasoningLevelLabel: String? = nil,
        renderStateStore: ChatRenderStateStore? = nil,
        variantInfoProvider: (Int) -> IOSConversationStore.VariantInfo? = { _ in nil },
        contentHashProvider: (ChatMessageRowModel, Bool) -> Int = { _, _ in 0 },
        liveTaskTailIDs: Set<String> = []
    ) -> NativeTimelineEntry {
        switch entry {
        case let .message(message):
            let facts = NativeTimelineMessageFacts(message: message.message, index: message.index)
            let variantInfo = variantInfoProvider(message.index).map {
                NativeTimelineVariantInfo(
                    variantCount: $0.variantCount,
                    selectedIndex: $0.selectedIndex
                )
            }
            return nativeMessageEntry(
                for: message,
                parts: facts.parts,
                facts: facts,
                isGenerationActive: isGenerationActive,
                viewportState: viewportState,
                displaySettingSignature: displaySettingSignature,
                generativeUiSettingSignature: generativeUiSettingSignature,
                renderStateRevision: renderStateRevision,
                reasoningLevelLabel: reasoningLevelLabel,
                renderStateStore: renderStateStore,
                variantInfo: variantInfo,
                contentHashProvider: contentHashProvider,
                liveTaskTailIDs: liveTaskTailIDs
            )
        case let .pendingAssistant(id):
            return NativeTimelineEntry(
                id: id,
                kind: .pendingAssistant,
                messageId: nil,
                message: nil,
                role: nil,
                index: nil,
                isLastMessage: false,
                isStreaming: false,
                hasEverStreamed: false,
                canAnimateInsertion: false,
                renderer: nil,
                renderToken: id,
                variantInfo: nil,
                renderState: nil,
                renderDigest: nil
            )
        case let .bottomAnchor(id):
            return NativeTimelineEntry(
                id: id,
                kind: .bottomAnchor,
                messageId: nil,
                message: nil,
                role: nil,
                index: nil,
                isLastMessage: false,
                isStreaming: false,
                hasEverStreamed: false,
                canAnimateInsertion: false,
                renderer: nil,
                renderToken: id,
                variantInfo: nil,
                renderState: nil,
                renderDigest: nil
            )
        }
    }

    private static func previousAssistantSourceBefore(
        index: Int,
        in messages: [UIMessage],
        factsAt: (Int) -> NativeTimelineMessageFacts
    ) -> String? {
        for prevIndex in messages.indices.prefix(upTo: index).reversed() {
            let prev = factsAt(prevIndex)
            guard prev.isVisibleInTimeline else { continue }
            guard prev.rawRole == .assistant, !prev.isVoiceCallSummaryCard else { return nil }
            if !prev.isGlobalStatusOnly { return prev.assistantSource }
        }
        return nil
    }

    static func isGlobalStatusOnly(_ message: UIMessage) -> Bool {
        guard message.role == MessageRole.assistant, message.annotations.isEmpty else { return false }
        if message.parts.count == 1, let text = message.parts.first as? UIMessagePart.Text,
           text.text == ChatViewModel.queuedTaskPlaceholderText { return true }
        return message.parts.allSatisfy { part in
            if let text = part as? UIMessagePart.Text {
                return text.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
            if part is UIMessagePart.Reasoning { return true }
            if let tool = part as? UIMessagePart.Tool { return !NativeTimelineToolFactsCache.facts(for: tool).isMediaBearing }
            return false
        }
    }

    private static func frozenStreamingContentHashIfNeeded(
        row: ChatMessageRowModel,
        renderState: ChatRenderState
    ) -> Int? {
        guard row.isStreaming, !renderState.liveRenderingEnabled else { return nil }
        var hasher = Hasher()
        hasher.combine(row.messageId)
        hasher.combine(renderState.rendererMode.rawValue)
        hasher.combine(renderState.frozenMarkdownSnapshot?.utf16.count ?? 0)
        return hasher.finalize()
    }

    private static func streamingTailRenderToken(
        row: ChatMessageRowModel,
        streamedMessageIDs: Set<String>
    ) -> String {
        var hasher = Hasher()
        hasher.combine(row.messageId)
        hasher.combine(row.isAssistantContinuation)
        hasher.combine(row.parts.count)
        hasher.combine(streamedMessageIDs.contains(row.messageId))
        for part in row.parts {
            switch part {
            case let text as UIMessagePart.Text:
                hasher.combine("text")
                hasher.combine(text.text.utf16.count)
                hasher.combine(String(text.text.suffix(16)))
            case let reasoning as UIMessagePart.Reasoning:
                hasher.combine("reasoning")
                hasher.combine(reasoning.reasoning.utf16.count)
                hasher.combine(reasoning.finishedAt != nil)
            case let tool as UIMessagePart.Tool:
                let toolFacts = NativeTimelineToolFactsCache.facts(for: tool)
                hasher.combine("tool")
                hasher.combine(toolFacts.toolCallId)
                hasher.combine(toolFacts.outputCount)
                hasher.combine(toolFacts.isExecuted)
            default:
                hasher.combine(String(describing: type(of: part)))
            }
        }
        return "\(row.messageId):stream-tail:\(hasher.finalize())"
    }

    private static func renderState(
        for entry: ChatTimelineMessageEntry,
        viewportState: ChatViewportState
    ) -> ChatRenderState {
        guard entry.renderer == .streamingAssistantMarkdown else {
            return ChatRenderState(
                rendererMode: .staticMarkdown,
                hasEverStreamed: false,
                liveRenderingEnabled: true,
                frozenMarkdownSnapshot: nil
            )
        }
        let live = entry.isLast &&
            entry.role == MessageRole.assistant &&
            !viewportState.liveRenderingFarFromBottom
        return ChatRenderState(
            rendererMode: live ? .streamingMarkdown : .frozen,
            hasEverStreamed: true,
            liveRenderingEnabled: live,
            frozenMarkdownSnapshot: nil
        )
    }

    private static func decorationEntry(
        id: String,
        kind: NativeTimelineEntryKind,
        renderToken: String
    ) -> NativeTimelineEntry {
        NativeTimelineEntry(
            id: id,
            kind: kind,
            messageId: nil,
            message: nil,
            role: nil,
            index: nil,
            isLastMessage: false,
            isStreaming: false,
            hasEverStreamed: false,
            canAnimateInsertion: false,
            renderer: nil,
            renderToken: renderToken,
            variantInfo: nil,
            renderState: nil,
            renderDigest: nil
        )
    }
}

