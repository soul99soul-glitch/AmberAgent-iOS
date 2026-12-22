import Foundation
import os
import SwiftUI

enum MacGatewayMessageReactionConstants {
    static let actorUser = "user"
    static let actorAgent = "agent"
    static let primaryConversationId = "00000000-0000-4000-8000-000000000001"
    static let defaultCloudOriginLedgerId = "cloud-main"
    static let regularWhitelist: [String] = ["👍", "🫶", "🎉", "❤️"]
    static let proactiveWhitelist: [String] = ["👍", "👎", "🫶", "🎉", "❤️"]
    // Menu choices belong to the user. Agent reactions are one emoji grapheme.
    nonisolated static func isAgentEmoji(_ value: String) -> Bool {
        guard value.count == 1 else { return false }
        let scalars = value.unicodeScalars
        guard let first = scalars.first else { return false }
        if first.isASCII {
            return first.properties.isEmoji && (value == "\(first)\u{FE0F}\u{20E3}" || value == "\(first)\u{20E3}")
        }
        let regional = 0x1F1E6...0x1F1FF
        if regional.contains(Int(first.value)) {
            return scalars.count == 2 && scalars.allSatisfy { regional.contains(Int($0.value)) }
        }
        if first.value == 0x1F3F4, scalars.last?.value == 0xE007F {
            return scalars.count > 2 && scalars.dropFirst().dropLast().allSatisfy { (0xE0020...0xE007E).contains($0.value) }
        }
        return scalars.split(separator: "\u{200D}", omittingEmptySubsequences: false).allSatisfy { component in
            guard let base = component.first, !base.isASCII, base.properties.isEmoji,
                  !base.properties.isEmojiModifier else { return false }
            var suffix = component.dropFirst()
            if suffix.first == "\u{FE0F}" { suffix = suffix.dropFirst() }
            return suffix.isEmpty || (base.properties.isEmojiModifierBase && suffix.count == 1
                && suffix.first?.properties.isEmojiModifier == true)
        }
    }

    static let featuresHeader = "X-Amber-Dialogue-Features"
    static let featureReplyRefV1 = "reply-ref-v1"
    static let featureReactionV1 = "reaction-v1"
    static let featureAttachmentsV1 = "attachments-v1"
    static let defaultFeaturesHeaderValue = "reply-ref-v1,reaction-v1,attachments-v1"
}

struct MacGatewayDialogueFeatureSupport: Codable, Equatable, Sendable {
    var negotiated: Bool = false
    var replyRef: Bool = false
    var reaction: Bool = false
    var attachments: Bool = false
    var raw: [String] = []

    static func parse(_ headerValue: String?) -> MacGatewayDialogueFeatureSupport {
        guard let trimmed = headerValue?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return MacGatewayDialogueFeatureSupport()
        }
        var seen = Set<String>()
        var tokens: [String] = []
        for part in trimmed.split(separator: ",") {
            let tok = part.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !tok.isEmpty, seen.insert(tok).inserted {
                tokens.append(tok)
            }
        }
        return MacGatewayDialogueFeatureSupport(
            negotiated: true,
            replyRef: seen.contains(MacGatewayMessageReactionConstants.featureReplyRefV1),
            reaction: seen.contains(MacGatewayMessageReactionConstants.featureReactionV1),
            attachments: seen.contains(MacGatewayMessageReactionConstants.featureAttachmentsV1),
            raw: tokens
        )
    }
}

struct MacGatewayMessageOriginRef: Codable, Equatable, Hashable, Sendable {
    var conversationId: String
    var originLedgerId: String
    var eventId: String

    var isValid: Bool {
        !conversationId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !originLedgerId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !eventId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var isLocalLedger: Bool {
        originLedgerId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasPrefix("local:")
    }

    var canonicalKey: String {
        [conversationId, originLedgerId, eventId].map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: "%", with: "%25")
                .replacingOccurrences(of: "|", with: "%7C")
        }.joined(separator: "|")
    }
}

/// Strictly 3 canonical IDs submitted to cloud on quote reply (never raw text).
struct MacGatewayCloudDialogueReplyRefInput: Codable, Equatable, Sendable {
    var conversationId: String
    var originLedgerId: String
    var eventId: String

    var isValid: Bool {
        !conversationId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !originLedgerId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !eventId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

/// Read-only canonical reply anchor returned by `GET /v2/dialogue/events` when `reply-ref-v1` is negotiated.
struct MacGatewayCloudDialogueReplyTo: Codable, Equatable, Sendable {
    var conversationId: String
    var originLedgerId: String
    var eventId: String
    var role: String
    var preview: String
    var unavailable: Bool = false

    init(
        conversationId: String,
        originLedgerId: String,
        eventId: String,
        role: String,
        preview: String,
        unavailable: Bool = false
    ) {
        self.conversationId = conversationId
        self.originLedgerId = originLedgerId
        self.eventId = eventId
        self.role = role
        self.preview = unavailable ? "" : preview
        self.unavailable = unavailable
    }

    private enum CodingKeys: String, CodingKey {
        case conversationId, originLedgerId, eventId, role, preview, unavailable
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        conversationId = try c.decodeIfPresent(String.self, forKey: .conversationId) ?? ""
        originLedgerId = try c.decodeIfPresent(String.self, forKey: .originLedgerId) ?? ""
        eventId = try c.decodeIfPresent(String.self, forKey: .eventId) ?? ""
        role = try c.decodeIfPresent(String.self, forKey: .role) ?? "user"
        unavailable = try c.decodeIfPresent(Bool.self, forKey: .unavailable) ?? false
        preview = unavailable ? "" : (try c.decodeIfPresent(String.self, forKey: .preview) ?? "")
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(conversationId, forKey: .conversationId)
        try c.encode(originLedgerId, forKey: .originLedgerId)
        try c.encode(eventId, forKey: .eventId)
        try c.encode(role, forKey: .role)
        try c.encode(unavailable ? "" : preview, forKey: .preview)
        if unavailable {
            try c.encode(true, forKey: .unavailable)
        }
    }

    var originRef: MacGatewayMessageOriginRef {
        MacGatewayMessageOriginRef(conversationId: conversationId, originLedgerId: originLedgerId, eventId: eventId)
    }

    var wireRefInput: MacGatewayCloudDialogueReplyRefInput {
        MacGatewayCloudDialogueReplyRefInput(conversationId: conversationId, originLedgerId: originLedgerId, eventId: eventId)
    }

    static func sanitizedPreview(from raw: String, maxCharacters: Int = 80) -> String {
        let stripped = stripAssistantBubbleSplitMarkers(text: raw)
        let collapsed = IOSContextCompactionFidelity.redactCredentials(stripped)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !collapsed.isEmpty else { return "" }
        if collapsed.count <= maxCharacters { return collapsed }
        return String(collapsed.prefix(max(0, maxCharacters - 1))).trimmingCharacters(in: .whitespaces) + "…"
    }
}

struct MacGatewayMessageReactionState: Codable, Equatable, Sendable {
    var emoji: String
    var seq: Int64 = 0
    var updatedAtMs: Int64 = 0
    var sourceLedgerId: String = ""
}

struct MacGatewayCloudDialogueReactionRequest: Codable, Equatable, Sendable {
    var conversationId: String
    var originLedgerId: String
    var requestId: String
    var baseSeq: Int64
    var emoji: String?

    private enum CodingKeys: String, CodingKey {
        case conversationId, originLedgerId, requestId, baseSeq, emoji
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(conversationId, forKey: .conversationId)
        try c.encode(originLedgerId, forKey: .originLedgerId)
        try c.encode(requestId, forKey: .requestId)
        try c.encode(baseSeq, forKey: .baseSeq)
        if let emoji {
            try c.encode(emoji, forKey: .emoji)
        } else {
            try c.encodeNil(forKey: .emoji)
        }
    }
}

struct MacGatewayCloudDialogueReactionResult: Codable, Equatable, Sendable {
    var target: MacGatewayMessageOriginRef? = nil
    var conversationId: String = ""
    var originLedgerId: String = ""
    var eventId: String = ""
    var actor: String = MacGatewayMessageReactionConstants.actorUser
    var emoji: String? = nil
    var seq: Int64 = 0
    var updatedAtMs: Int64 = 0
    var replayed: Bool = false
    var unchanged: Bool = false
    var conflict: Bool = false
    var reactionEventId: String? = nil

    var resolvedTarget: MacGatewayMessageOriginRef {
        if let target, target.isValid { return target }
        return MacGatewayMessageOriginRef(conversationId: conversationId, originLedgerId: originLedgerId, eventId: eventId)
    }

    private enum CodingKeys: String, CodingKey {
        case target, conversationId, originLedgerId, eventId, actor, emoji, seq, updatedAtMs, replayed, unchanged, conflict, reactionEventId
    }

    init(
        target: MacGatewayMessageOriginRef? = nil,
        conversationId: String = "",
        originLedgerId: String = "",
        eventId: String = "",
        actor: String = MacGatewayMessageReactionConstants.actorUser,
        emoji: String? = nil,
        seq: Int64 = 0,
        updatedAtMs: Int64 = 0,
        replayed: Bool = false,
        unchanged: Bool = false,
        conflict: Bool = false,
        reactionEventId: String? = nil
    ) {
        self.target = target
        self.conversationId = conversationId
        self.originLedgerId = originLedgerId
        self.eventId = eventId
        self.actor = actor
        self.emoji = emoji
        self.seq = seq
        self.updatedAtMs = updatedAtMs
        self.replayed = replayed
        self.unchanged = unchanged
        self.conflict = conflict
        self.reactionEventId = reactionEventId
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        target = try c.decodeIfPresent(MacGatewayMessageOriginRef.self, forKey: .target)
        conversationId = try c.decodeIfPresent(String.self, forKey: .conversationId) ?? target?.conversationId ?? ""
        originLedgerId = try c.decodeIfPresent(String.self, forKey: .originLedgerId) ?? target?.originLedgerId ?? ""
        eventId = try c.decodeIfPresent(String.self, forKey: .eventId) ?? target?.eventId ?? ""
        actor = try c.decodeIfPresent(String.self, forKey: .actor) ?? MacGatewayMessageReactionConstants.actorUser
        emoji = try c.decodeIfPresent(String.self, forKey: .emoji)
        seq = try c.decodeIfPresent(Int64.self, forKey: .seq) ?? 0
        updatedAtMs = try c.decodeIfPresent(Int64.self, forKey: .updatedAtMs) ?? 0
        replayed = try c.decodeIfPresent(Bool.self, forKey: .replayed) ?? false
        unchanged = try c.decodeIfPresent(Bool.self, forKey: .unchanged) ?? false
        conflict = try c.decodeIfPresent(Bool.self, forKey: .conflict) ?? false
        reactionEventId = try c.decodeIfPresent(String.self, forKey: .reactionEventId)
    }
}

struct MacGatewayCloudDialogueReactionConflictEnvelope: Codable, Equatable, Sendable {
    var error: String
    var current: MacGatewayCloudDialogueReactionResult
}

struct MacGatewayFoldedReactionEntry: Codable, Equatable, Sendable {
    var target: MacGatewayMessageOriginRef
    var actor: String
    var emoji: String?
    var seq: Int64
    var updatedAtMs: Int64
    var sourceLedgerId: String
}

/// Dual-ledger isolated reaction folding store persisted alongside cloud dialogue cursor (§5.2).
struct MacGatewayReactionFoldingLedger: Codable, Equatable, Sendable {
    var entries: [String: MacGatewayFoldedReactionEntry] = [:]
    var seenReactionEventIDs: [String] = []

    init() {}

    private enum CodingKeys: String, CodingKey { case entries, seenReactionEventIDs }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        let stored = try fields.decodeIfPresent([String: MacGatewayFoldedReactionEntry].self, forKey: .entries) ?? [:]
        for entry in stored.values { entries[Self.key(target: entry.target, actor: entry.actor)] = entry }
        seenReactionEventIDs = try fields.decodeIfPresent([String].self, forKey: .seenReactionEventIDs) ?? []
    }

    static func key(target: MacGatewayMessageOriginRef, actor: String) -> String {
        "\(target.canonicalKey)|\(actor.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())"
    }

    @discardableResult
    mutating func apply(
        reactionEventId: String?,
        target: MacGatewayMessageOriginRef,
        actor rawActor: String,
        emoji rawEmoji: String?,
        seq: Int64,
        updatedAtMs: Int64,
        sourceLedgerId: String,
        allowEqualSeq: Bool = false
    ) -> Bool {
        guard target.isValid else { return false }
        let actor = rawActor.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard actor == MacGatewayMessageReactionConstants.actorUser || actor == MacGatewayMessageReactionConstants.actorAgent else { return false }
        let eventKey = reactionEventId.map { "\(sourceLedgerId.utf8.count):\(sourceLedgerId)\($0)" }
        if let eventKey, seenReactionEventIDs.contains(eventKey) { return false }
        let trimmedEmoji = rawEmoji?.trimmingCharacters(in: .whitespacesAndNewlines)
        let emoji: String? = (trimmedEmoji?.isEmpty == false) ? trimmedEmoji : nil
        if let emoji {
            guard actor == MacGatewayMessageReactionConstants.actorAgent
                ? MacGatewayMessageReactionConstants.isAgentEmoji(emoji)
                : MacGatewayMessageReactionConstants.proactiveWhitelist.contains(emoji) else { return false }
        }
        let storageKey = Self.key(target: target, actor: actor)
        if let existing = entries[storageKey] {
            if existing.sourceLedgerId == sourceLedgerId {
                if allowEqualSeq {
                    if seq < existing.seq { return false }
                } else {
                    if seq <= existing.seq { return false }
                }
            } else if updatedAtMs < existing.updatedAtMs {
                return false
            }
        }
        entries[storageKey] = MacGatewayFoldedReactionEntry(
            target: target,
            actor: actor,
            emoji: emoji,
            seq: seq,
            updatedAtMs: updatedAtMs,
            sourceLedgerId: sourceLedgerId
        )
        if let eventKey {
            seenReactionEventIDs.append(eventKey)
            if seenReactionEventIDs.count > 500 {
                seenReactionEventIDs.removeFirst(seenReactionEventIDs.count - 500)
            }
        }
        return true
    }

    func reactions(for target: MacGatewayMessageOriginRef) -> [String: MacGatewayMessageReactionState] {
        guard target.isValid else { return [:] }
        var out: [String: MacGatewayMessageReactionState] = [:]
        for actor in [MacGatewayMessageReactionConstants.actorUser, MacGatewayMessageReactionConstants.actorAgent] {
            if let entry = entries[Self.key(target: target, actor: actor)],
               let emoji = entry.emoji?.trimmingCharacters(in: .whitespacesAndNewlines),
               !emoji.isEmpty {
                out[actor] = MacGatewayMessageReactionState(
                    emoji: emoji,
                    seq: entry.seq,
                    updatedAtMs: entry.updatedAtMs,
                    sourceLedgerId: entry.sourceLedgerId
                )
            }
        }
        return out
    }

    func currentSeq(for target: MacGatewayMessageOriginRef, actor: String = MacGatewayMessageReactionConstants.actorUser) -> Int64 {
        entries[Self.key(target: target, actor: actor)]?.seq ?? 0
    }
}

/// Per-message interaction metadata persisted in an atomic sidecar by `IOSConversationStore`
/// (preserves `originRef`, `replyTo`, and `reactions` without breaking KMP `Shared.framework` ABI).
struct IOSMessageInteractionMetadata: Codable, Equatable, Sendable {
    var originRef: MacGatewayMessageOriginRef? = nil
    var replyTo: MacGatewayCloudDialogueReplyTo? = nil
    var reactions: [String: MacGatewayMessageReactionState] = [:]

    init() {}

    private enum CodingKeys: String, CodingKey { case originRef, replyTo, reactions }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        originRef = try fields.decodeIfPresent(MacGatewayMessageOriginRef.self, forKey: .originRef)
        replyTo = try fields.decodeIfPresent(MacGatewayCloudDialogueReplyTo.self, forKey: .replyTo)
        reactions = try fields.decodeIfPresent([String: MacGatewayMessageReactionState].self, forKey: .reactions) ?? [:]
    }

    var isEmpty: Bool { originRef == nil && replyTo == nil && reactions.isEmpty }
}

@MainActor
@Observable
final class IOSMessageInteractionStore {
    @MainActor
    @Observable
    final class MessageSlot {
        let rawMessageId: String
        var metadata: IOSMessageInteractionMetadata

        init(rawMessageId: String, _ metadata: IOSMessageInteractionMetadata) {
            self.rawMessageId = rawMessageId
            self.metadata = metadata
        }
    }

    private struct PreHydrationMessageKey: Hashable {
        let convKey: String
        let msgKey: String
    }

    private static let persistQueue = DispatchQueue(
        label: "app.amber.message-interactions.persist",
        qos: .utility
    )
    private static var pendingFlushers: [URL: () -> Void] = [:]
    private static var pendingAsyncFlushers: [URL: () -> Void] = [:]

    private static func isTemporaryTestURL(_ url: URL) -> Bool {
        let tempPath = FileManager.default.temporaryDirectory.standardizedFileURL.path
        let targetPath = url.standardizedFileURL.path
        return targetPath.hasPrefix(tempPath)
            || targetPath.hasPrefix("/private\(tempPath)")
            || targetPath.contains("/tmp/")
    }

    @ObservationIgnored private let fileURL: URL
    @ObservationIgnored private(set) var byConversation: [String: [String: IOSMessageInteractionMetadata]] = [:]
    @ObservationIgnored private(set) var revision: UInt64 = 0
    @ObservationIgnored private(set) var isHydrated: Bool
    @ObservationIgnored private var slotsByKey: [String: MessageSlot] = [:]
    @ObservationIgnored private var pendingPersistTask: Task<Void, Never>?
    @ObservationIgnored private var hydrationTask: Task<Void, Never>?
    @ObservationIgnored private var preHydrationMutatedKeys: Set<PreHydrationMessageKey> = []
    @ObservationIgnored private var preHydrationRemovedMessages: [String: Set<String>] = [:]
    @ObservationIgnored private var preHydrationDeletedConversations: Set<String> = []
    @ObservationIgnored private var needsPersistAfterHydration = false
    @ObservationIgnored nonisolated(unsafe) private var lifecycleObservers: [NSObjectProtocol] = []

    init(fileURL: URL, asyncHydration: Bool? = nil) {
        self.fileURL = fileURL
        let useAsync = asyncHydration ?? !Self.isTemporaryTestURL(fileURL)
        self.isHydrated = !useAsync
        if useAsync {
            startAsyncHydration()
        } else {
            let standardized = fileURL.standardizedFileURL
            // Ensure any in-flight debounced write to the same file path lands before reloading.
            Self.pendingFlushers[standardized]?()
            Self.persistQueue.sync {}
            if let decoded = Self.readSnapshot(from: fileURL) {
                self.byConversation = decoded
            }
        }
        let center = NotificationCenter.default
        let resignObserver = center.addObserver(
            forName: UIApplication.willResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.flushPersistenceNow() }
        }
        let bgObserver = center.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.flushPersistenceNow() }
        }
        lifecycleObservers = [resignObserver, bgObserver]
    }

    deinit {
        for observer in lifecycleObservers {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    func awaitHydrationIfNeeded() async {
        if let hydrationTask {
            await hydrationTask.value
        }
    }

    private func startAsyncHydration() {
        let targetURL = fileURL
        let standardized = targetURL.standardizedFileURL
        // Non-blocking handoff: enqueue any debounced write on the serial persistQueue before reading.
        Self.pendingAsyncFlushers[standardized]?()
        hydrationTask = Task { @MainActor [weak self] in
            let decoded: [String: [String: IOSMessageInteractionMetadata]] = await withCheckedContinuation { continuation in
                Self.persistQueue.async {
                    continuation.resume(returning: Self.readSnapshot(from: targetURL) ?? [:])
                }
            }
            guard let self, !Task.isCancelled else { return }
            self.completeHydration(with: decoded)
        }
    }

    private func completeHydration(with diskData: [String: [String: IOSMessageInteractionMetadata]]) {
        guard !isHydrated else { return }
        isHydrated = true
        hydrationTask = nil

        let previous = byConversation
        let merged: [String: [String: IOSMessageInteractionMetadata]]
        if preHydrationMutatedKeys.isEmpty
            && preHydrationRemovedMessages.isEmpty
            && preHydrationDeletedConversations.isEmpty {
            merged = diskData
        } else {
            var next = diskData
            for convKey in preHydrationDeletedConversations {
                next.removeValue(forKey: convKey)
            }
            for (convKey, deletedIds) in preHydrationRemovedMessages {
                guard var records = next[convKey] else { continue }
                _ = Self.applyMessageRemovals(deletedIds, in: convKey, to: &records)
                next[convKey] = records.isEmpty ? nil : records
            }
            for key in preHydrationMutatedKeys {
                if let inMemoryValue = byConversation[key.convKey]?[key.msgKey], !inMemoryValue.isEmpty {
                    next[key.convKey, default: [:]][key.msgKey] = inMemoryValue
                } else {
                    next[key.convKey]?.removeValue(forKey: key.msgKey)
                    if next[key.convKey]?.isEmpty == true {
                        next.removeValue(forKey: key.convKey)
                    }
                }
            }
            preHydrationMutatedKeys.removeAll(keepingCapacity: false)
            preHydrationRemovedMessages.removeAll(keepingCapacity: false)
            preHydrationDeletedConversations.removeAll(keepingCapacity: false)
            merged = next
        }

        byConversation = merged
        if previous != merged {
            revision &+= 1
        }
        if !slotsByKey.isEmpty {
            for (slotKey, slot) in slotsByKey {
                let parts = slotKey.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false)
                guard parts.count == 2 else { continue }
                let convKey = String(parts[0])
                let msgKey = String(parts[1])
                let updated = merged[convKey]?[msgKey] ?? IOSMessageInteractionMetadata()
                let old = slot.metadata
                guard old != updated else { continue }
                slot.metadata = updated
                if old.replyTo != updated.replyTo || old.reactions.isEmpty != updated.reactions.isEmpty {
                    ChatTimelineRowLayoutInvalidation.markRowDirty(slot.rawMessageId)
                }
            }
        }
        if needsPersistAfterHydration {
            needsPersistAfterHydration = false
            schedulePersist()
        }
    }

    private static func slotKey(convKey: String, msgKey: String) -> String {
        "\(convKey)|\(msgKey)"
    }

    /// Targeted per-message observable lookup: mutating one message's reaction or reply
    /// only invalidates that message's `LocalMessageInteractions` view instead of all rows.
    func observedMetadata(for messageId: String, in conversationId: String) -> IOSMessageInteractionMetadata {
        let convKey = conversationId.lowercased()
        let msgKey = messageId.lowercased()
        let key = Self.slotKey(convKey: convKey, msgKey: msgKey)
        if let slot = slotsByKey[key] {
            return slot.metadata
        }
        let current = byConversation[convKey]?[msgKey] ?? IOSMessageInteractionMetadata()
        let slot = MessageSlot(rawMessageId: messageId, current)
        slotsByKey[key] = slot
        return slot.metadata
    }

    func metadata(for messageId: String, in conversationId: String) -> IOSMessageInteractionMetadata {
        byConversation[conversationId.lowercased()]?[messageId.lowercased()] ?? IOSMessageInteractionMetadata()
    }

    func setMetadata(_ meta: IOSMessageInteractionMetadata, for messageId: String, in conversationId: String) {
        let convKey = conversationId.lowercased()
        let msgKey = messageId.lowercased()
        let previous = byConversation[convKey]?[msgKey] ?? IOSMessageInteractionMetadata()
        if !isHydrated {
            preHydrationRemovedMessages[convKey]?.remove(msgKey)
            if preHydrationRemovedMessages[convKey]?.isEmpty == true {
                preHydrationRemovedMessages.removeValue(forKey: convKey)
            }
            preHydrationMutatedKeys.insert(PreHydrationMessageKey(convKey: convKey, msgKey: msgKey))
            needsPersistAfterHydration = true
        }
        guard previous != meta else { return }
        var convMap = byConversation[convKey] ?? [:]
        if meta.isEmpty {
            convMap.removeValue(forKey: msgKey)
        } else {
            convMap[msgKey] = meta
        }
        if convMap.isEmpty {
            byConversation.removeValue(forKey: convKey)
        } else {
            byConversation[convKey] = convMap
        }
        revision &+= 1
        let key = Self.slotKey(convKey: convKey, msgKey: msgKey)
        if let slot = slotsByKey[key], slot.metadata != meta {
            slot.metadata = meta
        }
        if previous.replyTo != meta.replyTo || previous.reactions.isEmpty != meta.reactions.isEmpty {
            ChatTimelineRowLayoutInvalidation.markRowDirty(messageId)
        }
        schedulePersist()
    }

    func recordOriginAndReply(
        originRef: MacGatewayMessageOriginRef?,
        replyTo: MacGatewayCloudDialogueReplyTo?,
        for messageId: String,
        in conversationId: String
    ) {
        finishHydrationSynchronously()
        var meta = metadata(for: messageId, in: conversationId)
        if let originRef { meta.originRef = originRef }
        if let replyTo { meta.replyTo = replyTo }
        setMetadata(meta, for: messageId, in: conversationId)
    }

    func toggleLocalUserReaction(emoji: String, for messageId: String, in conversationId: String) {
        guard MacGatewayMessageReactionConstants.proactiveWhitelist.contains(emoji) else { return }
        finishHydrationSynchronously()
        var meta = metadata(for: messageId, in: conversationId)
        let convKey = conversationId.lowercased()
        let msgKey = messageId.lowercased()
        let localLedger = "local:\(convKey)"
        if meta.originRef == nil {
            meta.originRef = MacGatewayMessageOriginRef(conversationId: convKey, originLedgerId: localLedger, eventId: msgKey)
        }
        let current = meta.reactions[MacGatewayMessageReactionConstants.actorUser]
        if current?.emoji == emoji {
            meta.reactions.removeValue(forKey: MacGatewayMessageReactionConstants.actorUser)
        } else {
            let nextSeq = (current?.seq ?? 0) + 1
            let nowMs = Int64(Date().timeIntervalSince1970 * 1_000)
            meta.reactions[MacGatewayMessageReactionConstants.actorUser] = MacGatewayMessageReactionState(
                emoji: emoji,
                seq: nextSeq,
                updatedAtMs: nowMs,
                sourceLedgerId: localLedger
            )
        }
        setMetadata(meta, for: messageId, in: conversationId)
    }

    @discardableResult
    func applyLocalAgentReaction(
        emoji: String?,
        for messageId: String,
        in conversationId: String
    ) -> IOSLocalAgentReactionResult {
        let normalizedEmoji = emoji?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        if let normalizedEmoji, !MacGatewayMessageReactionConstants.isAgentEmoji(normalizedEmoji) {
            return IOSLocalAgentReactionResult(
                applied: false,
                changed: false,
                emoji: normalizedEmoji,
                messageId: messageId,
                error: "unsupported_emoji"
            )
        }
        finishHydrationSynchronously()
        var meta = metadata(for: messageId, in: conversationId)
        let convKey = conversationId.lowercased()
        let msgKey = messageId.lowercased()
        let localLedger = "local:\(convKey)"
        let current = meta.reactions[MacGatewayMessageReactionConstants.actorAgent]
        if current?.emoji == normalizedEmoji {
            return IOSLocalAgentReactionResult(
                applied: true,
                changed: false,
                emoji: normalizedEmoji,
                messageId: messageId
            )
        }
        if meta.originRef == nil {
            meta.originRef = MacGatewayMessageOriginRef(conversationId: convKey, originLedgerId: localLedger, eventId: msgKey)
        }
        if let normalizedEmoji {
            let nextSeq = (current?.seq ?? 0) + 1
            let nowMs = Int64(Date().timeIntervalSince1970 * 1_000)
            meta.reactions[MacGatewayMessageReactionConstants.actorAgent] = MacGatewayMessageReactionState(
                emoji: normalizedEmoji,
                seq: nextSeq,
                updatedAtMs: nowMs,
                sourceLedgerId: localLedger
            )
        } else {
            meta.reactions.removeValue(forKey: MacGatewayMessageReactionConstants.actorAgent)
        }
        setMetadata(meta, for: messageId, in: conversationId)
        return IOSLocalAgentReactionResult(
            applied: true,
            changed: true,
            emoji: normalizedEmoji,
            messageId: messageId
        )
    }

    private static func applyMessageRemovals(
        _ deleted: Set<String>,
        in key: String,
        to records: inout [String: IOSMessageInteractionMetadata]
    ) -> [String] {
        for id in deleted { records.removeValue(forKey: id) }
        var updatedReplyIDs: [String] = []
        for (id, record) in records {
            guard var reply = record.replyTo, !reply.unavailable,
                  reply.conversationId.lowercased() == key, reply.originLedgerId.lowercased() == "local:\(key)",
                  deleted.contains(reply.eventId.lowercased()) else { continue }
            reply.preview = ""
            reply.unavailable = true
            records[id]?.replyTo = reply
            updatedReplyIDs.append(id)
        }
        return updatedReplyIDs
    }

    func removeMessages(_ messageIds: Set<String>, in conversationId: String) {
        guard !messageIds.isEmpty else { return }
        let key = conversationId.lowercased()
        let deleted = Set(messageIds.map { $0.lowercased() })
        if !isHydrated {
            preHydrationRemovedMessages[key, default: []].formUnion(deleted)
            for id in deleted {
                preHydrationMutatedKeys.remove(PreHydrationMessageKey(convKey: key, msgKey: id))
            }
            needsPersistAfterHydration = true
        }
        guard var records = byConversation[key] else { return }
        let previous = records
        let updatedReplyIDs = Self.applyMessageRemovals(deleted, in: key, to: &records)
        guard previous != records else { return }
        byConversation[key] = records.isEmpty ? nil : records
        revision &+= 1
        for id in deleted {
            let sKey = Self.slotKey(convKey: key, msgKey: id)
            if let slot = slotsByKey.removeValue(forKey: sKey) {
                slot.metadata = IOSMessageInteractionMetadata()
            }
        }
        for id in updatedReplyIDs {
            let sKey = Self.slotKey(convKey: key, msgKey: id)
            if let slot = slotsByKey[sKey], let updated = records[id] {
                slot.metadata = updated
            }
        }
        schedulePersist()
    }

    func removeConversations(_ ids: Set<String>) {
        guard !ids.isEmpty else { return }
        let loweredIDs = Set(ids.map { $0.lowercased() })
        if !isHydrated {
            preHydrationDeletedConversations.formUnion(loweredIDs)
            for convKey in loweredIDs {
                preHydrationRemovedMessages.removeValue(forKey: convKey)
            }
            preHydrationMutatedKeys = preHydrationMutatedKeys.filter { !loweredIDs.contains($0.convKey) }
            needsPersistAfterHydration = true
        }
        let remaining = byConversation.filter { !loweredIDs.contains($0.key) }
        guard remaining.count != byConversation.count else { return }
        byConversation = remaining
        revision &+= 1
        if !slotsByKey.isEmpty {
            for convKey in loweredIDs {
                let prefix = "\(convKey)|"
                for key in slotsByKey.keys where key.hasPrefix(prefix) {
                    slotsByKey.removeValue(forKey: key)?.metadata = IOSMessageInteractionMetadata()
                }
            }
        }
        schedulePersist()
    }

    func flushPersistenceNow() {
        if !isHydrated {
            guard needsPersistAfterHydration else { return }
            finishHydrationSynchronously()
        }
        guard pendingPersistTask != nil else { return }
        pendingPersistTask?.cancel()
        pendingPersistTask = nil
        let targetURL = fileURL
        let standardized = targetURL.standardizedFileURL
        Self.pendingFlushers.removeValue(forKey: standardized)
        Self.pendingAsyncFlushers.removeValue(forKey: standardized)
        let snapshot = byConversation
        Self.persistQueue.sync {
            Self.writeSnapshot(snapshot, to: targetURL)
        }
    }

    private func finishHydrationSynchronously() {
        guard !isHydrated else { return }
        // Read existing fields before read-modify-write operations or an immediate flush.
        hydrationTask?.cancel()
        let targetURL = fileURL
        let decoded = Self.persistQueue.sync { Self.readSnapshot(from: targetURL) ?? [:] }
        completeHydration(with: decoded)
    }

    private func enqueuePendingPersistAsyncIfNeeded() {
        guard isHydrated, pendingPersistTask != nil else { return }
        pendingPersistTask?.cancel()
        pendingPersistTask = nil
        let targetURL = fileURL
        let standardized = targetURL.standardizedFileURL
        Self.pendingFlushers.removeValue(forKey: standardized)
        Self.pendingAsyncFlushers.removeValue(forKey: standardized)
        let snapshot = byConversation
        Self.persistQueue.async {
            Self.writeSnapshot(snapshot, to: targetURL)
        }
    }

    private func schedulePersist() {
        guard isHydrated else {
            needsPersistAfterHydration = true
            return
        }
        let targetURL = fileURL
        let standardized = targetURL.standardizedFileURL
        Self.pendingFlushers[standardized] = { [weak self] in
            self?.flushPersistenceNow()
        }
        Self.pendingAsyncFlushers[standardized] = { [weak self] in
            self?.enqueuePendingPersistAsyncIfNeeded()
        }
        pendingPersistTask?.cancel()
        pendingPersistTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(200))
            } catch {
                return
            }
            guard let self, !Task.isCancelled else { return }
            self.pendingPersistTask = nil
            Self.pendingFlushers.removeValue(forKey: standardized)
            Self.pendingAsyncFlushers.removeValue(forKey: standardized)
            let snapshot = self.byConversation
            Self.persistQueue.async {
                Self.writeSnapshot(snapshot, to: targetURL)
            }
        }
    }

    private nonisolated static func readSnapshot(
        from fileURL: URL
    ) -> [String: [String: IOSMessageInteractionMetadata]]? {
        guard let data = try? Data(contentsOf: fileURL) else { return nil }
        return try? JSONDecoder().decode([String: [String: IOSMessageInteractionMetadata]].self, from: data)
    }

    private nonisolated static func writeSnapshot(
        _ snapshot: [String: [String: IOSMessageInteractionMetadata]],
        to fileURL: URL
    ) {
        let dir = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        try? data.write(to: fileURL, options: .atomic)
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
