import Foundation
import Combine
import Shared

/// Routes a plain text delta to the mounted live row before publishing structure.
/// All terminal/tool events still publish in order, including events coalesced by
/// SwiftUI. This owner itself is not observable; only structuralSignal is observed.
@MainActor
final class ChatTimelineUpdates {
    let signals = PassthroughSubject<ChatMessageUpdateSignal, Never>()
    let inlineApprovalRequestIDs = CurrentValueSubject<Set<String>, Never>([])
    let projectionCache = NativeTimelineProjectionCache()
    private(set) var structuralMessages: [UIMessage] = []
    private(set) var latestSignal = ChatMessageUpdateSignal()
    private var trackedMessages: [UIMessage] = []
    private var loadedIdentitiesByObjectID: [ObjectIdentifier: ChatMessageContentIdentity] = [:]
    private var lastTailIdentity: ChatMessageContentIdentity?
    private var canBypassNextStreamDelta = false
    private var tailHasBodyText = false
    private var consumerOwner: UUID?
    private var consume: ((UIMessage, ChatMessageUpdateSignal) -> Bool)?

    func attach(owner: UUID, consume: @escaping (UIMessage, ChatMessageUpdateSignal) -> Bool) {
        consumerOwner = owner
        self.consume = consume
    }

    func detach(owner: UUID) {
        guard consumerOwner == owner else { return }
        setInlineApprovalRequestIDs([], owner: owner)
        consumerOwner = nil
        consume = nil
    }

    func setInlineApprovalRequestIDs(_ ids: Set<String>, owner: UUID) {
        guard consumerOwner == owner, inlineApprovalRequestIDs.value != ids else { return }
        inlineApprovalRequestIDs.send(ids)
    }

    /// True means the caller must publish its structural signal. Raw signal
    /// consumers keep receiving every event even when the timeline stays quiet.
    @discardableResult
    func publish(_ signal: ChatMessageUpdateSignal, messages: [UIMessage]) -> Bool {
        #if DEBUG
        if ChatRenderProbe.enabled {
            ChatRenderProbe.record("timeline-publish:\(signal.event)")
        }
        #endif
        latestSignal = signal
        defer { signals.send(signal) }
        if signal.event == .assistantStreamDelta {
            guard let tail = messages.last else {
                switch signal.event {
        case .conversationLoaded, .conversationSwitched, .branchChanged:
            projectionCache.prepareDisplayTextsForWindowReset(messages: messages)
        default:
            projectionCache.prepareDisplayTexts(messages: messages)
        }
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
                switch signal.event {
        case .conversationLoaded, .conversationSwitched, .branchChanged:
            projectionCache.prepareDisplayTextsForWindowReset(messages: messages)
        default:
            projectionCache.prepareDisplayTexts(messages: messages)
        }
                ChatRenderProbe.record("tail-fastpath:fail-no-prev-identity")
                structuralMessages = messages
                updateTrackedIdentities(for: messages)
                tailHasBodyText = Self.hasBodyText(tail)
                canBypassNextStreamDelta = Self.canPrepareStreamBypass(for: tail)
                lastTailIdentity = canBypassNextStreamDelta ? loadedIdentitiesByObjectID[ObjectIdentifier(tail)] : nil
                return true
            }
            if canUpdateOnlyTail(messages, previousTailIdentity: previousTailIdentity) {
                // The identity check above also validates history and mutable metadata.
                // Only this replaced tail needs new display facts before the live consumer runs.
                projectionCache.prepareTailDisplayTexts(tail, replacing: previousTailIdentity.message)
                if consume?(tail, signal) == true {
                    let nextTailIdentity = ChatMessageContentIdentity(
                        reusingMetadataFrom: previousTailIdentity,
                        message: tail
                    )
                    trackedMessages[trackedMessages.count - 1] = tail
                    loadedIdentitiesByObjectID.removeValue(forKey: ObjectIdentifier(previousTailIdentity.message))
                    loadedIdentitiesByObjectID[ObjectIdentifier(tail)] = nextTailIdentity
                    lastTailIdentity = nextTailIdentity
                    return false
                }
            } else {
                switch signal.event {
        case .conversationLoaded, .conversationSwitched, .branchChanged:
            projectionCache.prepareDisplayTextsForWindowReset(messages: messages)
        default:
            projectionCache.prepareDisplayTexts(messages: messages)
        }
            }
            structuralMessages = messages
            updateTrackedIdentities(for: messages)
            tailHasBodyText = Self.hasBodyText(tail)
            canBypassNextStreamDelta = Self.canPrepareStreamBypass(for: tail)
            lastTailIdentity = canBypassNextStreamDelta ? loadedIdentitiesByObjectID[ObjectIdentifier(tail)] : nil
            return true
        }
        switch signal.event {
        case .conversationLoaded, .conversationSwitched, .branchChanged:
            projectionCache.prepareDisplayTextsForWindowReset(messages: messages)
        default:
            projectionCache.prepareDisplayTexts(messages: messages)
        }
        structuralMessages = messages
        if let tail = messages.last, Self.canPrepareStreamBypass(for: tail) {
            updateTrackedIdentities(for: messages)
            tailHasBodyText = Self.hasBodyText(tail)
            canBypassNextStreamDelta = true
            lastTailIdentity = loadedIdentitiesByObjectID[ObjectIdentifier(tail)]
        } else {
            trackedMessages = messages
            loadedIdentitiesByObjectID.removeAll(keepingCapacity: true)
            lastTailIdentity = nil
            tailHasBodyText = messages.last.map(Self.hasBodyText) ?? false
            canBypassNextStreamDelta = false
        }
        return true
    }

    private static func canPrepareStreamBypass(for tail: UIMessage) -> Bool {
        guard tail.role == MessageRole.assistant, tail.finishedAt == nil else { return false }
        return tail.parts.contains { $0 is UIMessagePart.Text || $0 is UIMessagePart.Reasoning }
    }

    private func metadataCheckStartIndex(for count: Int) -> Int {
        let upper = max(0, count - 1)
        guard let cachedStart = projectionCache.cachedLoadedStartIndex else {
            return max(0, count - NativeChatTimelineView.historyPageSize)
        }
        return min(max(0, cachedStart), upper)
    }

    private func updateTrackedIdentities(for messages: [UIMessage]) {
        let metadataCheckStart = metadataCheckStartIndex(for: messages.count)
        var nextLoaded: [ObjectIdentifier: ChatMessageContentIdentity] = [:]
        nextLoaded.reserveCapacity(max(0, messages.count - metadataCheckStart))
        for index in metadataCheckStart ..< messages.count {
            let message = messages[index]
            let key = ObjectIdentifier(message)
            if let existing = loadedIdentitiesByObjectID[key], existing.matches(message) {
                nextLoaded[key] = existing
            } else if let prepared = projectionCache.preparedIdentity(for: message) {
                nextLoaded[key] = prepared
            } else {
                nextLoaded[key] = ChatMessageContentIdentity(message)
            }
        }
        trackedMessages = messages
        loadedIdentitiesByObjectID = nextLoaded
    }

    private func canUpdateOnlyTail(
        _ messages: [UIMessage],
        previousTailIdentity: ChatMessageContentIdentity
    ) -> Bool {
        let previous = previousTailIdentity.message
        guard trackedMessages.count == messages.count else {
            ChatRenderProbe.record("tail-fastpath:fail-count")
            return false
        }
        guard let current = messages.last else {
            ChatRenderProbe.record("tail-fastpath:fail-no-current")
            return false
        }
        guard previous.id == current.id else {
            ChatRenderProbe.record("tail-fastpath:fail-id")
            return false
        }
        guard current.role == .assistant else {
            ChatRenderProbe.record("tail-fastpath:fail-role")
            return false
        }
        guard (previous.finishedAt == nil) == (current.finishedAt == nil) else {
            ChatRenderProbe.record("tail-fastpath:fail-finishedAt")
            return false
        }
        guard previous.parts.count == current.parts.count else {
            ChatRenderProbe.record("tail-fastpath:fail-parts-count")
            return false
        }
        guard previous.annotations == current.annotations else {
            ChatRenderProbe.record("tail-fastpath:fail-annotations")
            return false
        }
        guard previous.modelId == current.modelId, previous.translation == current.translation else {
            ChatRenderProbe.record("tail-fastpath:fail-model-or-translation")
            return false
        }
        guard tailHasBodyText == Self.hasBodyText(current) else {
            ChatRenderProbe.record("tail-fastpath:fail-tailHasBodyText")
            return false
        }
        guard previousTailIdentity.hasSameMetadata(as: current.parts) else {
            ChatRenderProbe.record("tail-fastpath:fail-metadata")
            return false
        }
        let historyCount = max(0, messages.count - 1)
        let metadataCheckStart = metadataCheckStartIndex(for: messages.count)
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
            return false
        }
        for index in metadataCheckStart..<historyCount {
            let message = messages[index]
            guard let identity = loadedIdentitiesByObjectID[ObjectIdentifier(message)],
                  identity.matches(message) else {
                ChatRenderProbe.record("tail-fastpath:fail-history-match")
                return false
            }
        }
        let partsMatch = zip(previous.parts, current.parts).allSatisfy { old, new in
            if old is UIMessagePart.Text, new is UIMessagePart.Text { return true }
            if let old = old as? UIMessagePart.Reasoning, let new = new as? UIMessagePart.Reasoning {
                return (old.finishedAt == nil) == (new.finishedAt == nil)
            }
            return old === new
        }
        guard partsMatch else {
            ChatRenderProbe.record("tail-fastpath:fail-parts-identity")
            return false
        }
        ChatRenderProbe.record("tail-fastpath:hit")
        return true
    }

    private static func hasBodyText(_ message: UIMessage) -> Bool {
        message.parts.contains { ($0 as? UIMessagePart.Text)?.text.contains { !$0.isWhitespace } == true }
    }
}
