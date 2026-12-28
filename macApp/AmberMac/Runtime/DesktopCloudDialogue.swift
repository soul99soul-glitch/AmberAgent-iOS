import CryptoKit
import Foundation

struct DesktopCloudDialogueEvent: Codable, Equatable, Sendable {
    let id: String
    let kind: String
    let text: String
    let seq: Int64
    var conversationId: String?
    var originLedgerId: String?
    var ledgerId: String?
    var voiceMessage: DialogueVoiceMessage?
    var voice: DialogueVoiceMessage? {
        guard !isUser, voiceMessage?.supported == true else { return nil }
        return voiceMessage
    }

    func body(hasClip: Bool) -> String {
        guard let voice else { return text }
        let caption = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let spokenOnly = voice.pureVoice == true || caption.isEmpty || caption == voice.transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        if hasClip { return spokenOnly ? "" : text }
        if spokenOnly { return voice.transcript }
        return text.contains(voice.transcript) ? text : text + "\n" + voice.transcript
    }

    var replyTo: DesktopReplyTo?
    var attachments: [DesktopDialogueAttachmentMeta]? = nil
    var target: DesktopMessageOriginRef?
    var actor: String?
    var approvalId: String? = nil
    var emoji: String?
    var createdAtMs: Int64? = nil
    var updatedAtMs: Int64? = nil
    /// Local projection timestamp resolved during `apply`: prefers `createdAtMs` (> 0) over arrival time.
    var receivedAtMs: Int64? = nil
    var workItemId: String?
    var causedByRequestId: String? = nil
    var outcome: String? = nil
    struct Proactive: Codable, Equatable, Sendable {
        let signalId: String
        var topicKey: String? = nil
        var category: String? = nil
        var title: String? = nil
        var urgency: String? = nil
        var silent: Bool? = nil
        var sourceLabel: String? = nil
        var actions: [String]? = nil
        var checkPrompt: String? = nil
        var wakeupId: String? = nil
        var originSignalId: String? = nil
    }
    var proactive: Proactive?
    var privateAudienceOnly: Bool?
    var omitOriginSuffix: Bool?
    var sourceKind: String?
    var localDeviceId: String?
    var localConversationId: String?
    var localAnchorMessageId: String?

    var isLegacySilentNote: Bool {
        kind == "proactive_message" && privateAudienceOnly != true && proactive?.category == "OPEN_LOOP"
            && proactive?.urgency?.lowercased() == "digest" && proactive?.silent == true
    }

    var usesPersonaName: Bool {
        kind == "proactive_message" &&
            (omitOriginSuffix == true || sourceKind == "open_loop_storyline" || sourceKind == "spontaneous_checkin")
    }

    func displayName(_ persona: String) -> String {
        if isUser { return "你" }
        return usesPersonaName ? persona : persona + "·云端"
    }

    var origin: DesktopMessageOriginRef? {
        guard let conversationId else { return nil }
        return DesktopMessageOriginRef(conversationId: conversationId, originLedgerId: originLedgerId ?? ledgerId ?? "cloud-main", eventId: id)
    }
    var isUser: Bool { kind == "user_message" || kind == "followup" }

    /// Prefers server `createdAtMs` when positive; falls back to `receivedAtMs`, `updatedAtMs`, or `fallback`.
    func resolvedTimestampMs(fallback: Int64) -> Int64 {
        effectiveTimestampMs ?? fallback
    }

    var effectiveTimestampMs: Int64? {
        if let createdAtMs, createdAtMs > 0 { return createdAtMs }
        if let receivedAtMs, receivedAtMs > 0 { return receivedAtMs }
        if let updatedAtMs, updatedAtMs > 0 { return updatedAtMs }
        return nil
    }

    var displayDate: Date? {
        effectiveTimestampMs.map { Date(timeIntervalSince1970: Double($0) / 1_000) }
    }
}

// A malformed optional extension must not discard the rest of a dialogue page.
private extension KeyedDecodingContainer {
    func decodeIfPresent(_ type: DialogueVoiceMessage.Type, forKey key: Key) throws -> DialogueVoiceMessage? {
        try? decode(type, forKey: key)
    }
}

struct DesktopCloudNoteView: Codable, Equatable, Sendable {
    var title: String?
    var body: String?
    var read: Bool?
    var pinned: Bool?
}

struct DesktopCloudDialoguePage: Codable, Sendable {
    var noteViews: [String: DesktopCloudNoteView]? = nil
    let items: [DesktopCloudDialogueEvent]
    let nextCursor: Int64
    var soulRevision: Int64? = nil
    var dismissedProactiveSignalIds: [String]? = nil
    var restoredProactiveSignalIds: [String]? = nil
    var restoredProactiveEvents: [DesktopCloudDialogueEvent]? = nil

    var restoredIDs: Set<String> {
        Set(restoredProactiveSignalIds ?? []).subtracting(dismissedProactiveSignalIds ?? [])
    }
}

struct DesktopCloudDialogueProjection: Codable, Sendable {
    static let primaryConversationID = "00000000-0000-4000-8000-000000000001"
    var messages: [DesktopCloudDialogueEvent] = []
    var reactions = DesktopReactionFoldingLedger()
    var cursor: Int64 = 0
    var features = DesktopDialogueFeatureSupport()
    /// Older cached projections discarded server creation times. Re-read that scope once.
    var timestampVersion: Int? = 1
    private var silentOrigins: Set<DesktopMessageOriginRef>?
    private(set) var dismissedProactiveSignalIds: Set<String>?
    private(set) var noteViews: [String: DesktopCloudNoteView]?
    private(set) var restoredNotes: [DesktopCloudDialogueEvent]?

    // Keep only identifiers, so a later reply cannot reintroduce an old digest via its preview.
    mutating func removeSilentNotes() {
        for event in messages where event.isLegacySilentNote {
            if let origin = event.origin {
                if silentOrigins == nil { silentOrigins = [] }
                silentOrigins?.insert(origin)
            }
        }
        guard let silentOrigins else { return }
        messages.removeAll { $0.isLegacySilentNote }
        for index in messages.indices {
            if let target = messages[index].replyTo?.originRef, silentOrigins.contains(target) {
                messages[index].replyTo = nil
            }
        }
    }

    var proactiveCards: [DesktopProactiveCard] {
        var seen = Set<String>()
        return (messages + (restoredNotes ?? [])).reversed().compactMap { event in
            guard let card = DesktopProactiveCard.fromDialogueEvent(event),
                  dismissedProactiveSignalIds?.contains(card.signalId) != true,
                  seen.insert(card.signalId).inserted else { return nil }
            return card.applying(noteViews?[card.signalId])
        }
    }

    mutating func apply(
        _ page: DesktopCloudDialoguePage,
        conversationID: String,
        nowMs: Int64 = Int64((Date().timeIntervalSince1970 * 1_000).rounded())
    ) {
        if conversationID == Self.primaryConversationID, let views = page.noteViews {
            noteViews = views
        }
        if conversationID == Self.primaryConversationID, page.restoredProactiveSignalIds != nil {
            // Restoration is a wall projection only. Never replay an old chat, sound or push.
            let restored = page.restoredIDs
            dismissedProactiveSignalIds?.subtract(restored)
            restoredNotes = page.restoredProactiveEvents?.filter { event in
                event.kind == "proactive_message" && event.privateAudienceOnly != true &&
                    (event.conversationId ?? Self.primaryConversationID) == conversationID &&
                    event.proactive.map { restored.contains($0.signalId) } == true
            }
        }
        if let ids = page.dismissedProactiveSignalIds, !ids.isEmpty {
            dismissedProactiveSignalIds = (dismissedProactiveSignalIds ?? []).union(ids)
        }
        for var event in page.items {
            // Native events recorded before conversation scoping belong to the primary chat.
            event.conversationId = event.conversationId ?? Self.primaryConversationID
            guard event.conversationId == conversationID else { continue }
            if event.kind == "message_reaction" {
                guard let actor = event.actor, let target = event.target,
                      target.conversationId == conversationID else { continue }
                reactions.apply(reactionEventId: event.id, target: target, actor: actor,
                                emoji: event.emoji, seq: event.seq, updatedAtMs: event.updatedAtMs ?? 0,
                                sourceLedgerId: event.originLedgerId ?? event.ledgerId ?? target.originLedgerId)
            } else if ["user_message", "followup", "assistant_reply", "task_result", "proactive_message"].contains(event.kind),
                      (!event.text.isEmpty || event.voice != nil), let origin = event.origin, origin.isValid,
                      !messages.contains(where: { $0.origin == origin }) {
                event.receivedAtMs = event.resolvedTimestampMs(fallback: nowMs)
                messages.append(event)
            }
        }
        removeSilentNotes()
        if let dismissed = dismissedProactiveSignalIds {
            messages.removeAll { event in
                guard event.kind == "proactive_message", let id = event.proactive?.signalId else { return false }
                return dismissed.contains(id)
            }
        }
        if messages.count > 200 { messages.removeFirst(messages.count - 200) }
        cursor = max(cursor, page.nextCursor)
    }
}

struct DesktopCloudDialogueSubmission: Encodable, Equatable, Sendable {
    var requestId = UUID().uuidString.lowercased()
    let conversationId: String
    let text: String
    let replyTo: DesktopMessageOriginRef?
    var attachments: [DesktopDialogueAttachmentInput]? = nil
}

struct DesktopCloudDialogueReceipt: Decodable, Sendable {
    let eventId: String
    let requestId: String
    var workItemIds: [String]? = nil
    var negotiatedDelivery: Bool?
}

extension DesktopCloudClient {
    func dialoguePage(conversationID: String?, after: Int64, limit: Int = 100) async throws -> (DesktopCloudDialoguePage, DesktopDialogueFeatureSupport) {
        var path = URLComponents()
        path.path = "/v2/dialogue/events"
        path.queryItems = [URLQueryItem(name: "after", value: String(after)), URLQueryItem(name: "limit", value: String(limit))]
        if let conversationID { path.queryItems?.append(URLQueryItem(name: "conversationId", value: conversationID)) }
        guard let route = path.string else { throw DesktopCloudError.invalidResponse }
        let (status, data, headers) = try await sendRawWithHeaders("GET", route, headers: Self.dialogueHeaders)
        if let error = Self.responseError(status: status, data: data) { throw error }
        let features = DesktopDialogueFeatureSupport.parse(headers.first {
            $0.key.caseInsensitiveCompare(DesktopMessageReactionConstants.dialogueFeaturesHeader) == .orderedSame
        }?.value)
        return (try decode(data), features)
    }

    func noteArchiveSnapshot() async throws -> Set<String> {
        struct Snapshot: Decodable { let throughSeq: Int64; let signalIds: [String] }
        let snapshot: Snapshot = try decode(await send("GET", "/v2/proactive/notes/snapshot"))
        guard snapshot.throughSeq >= 0, snapshot.signalIds.allSatisfy({
            $0.wholeMatch(of: #/[A-Za-z0-9_-]{1,48}/#) != nil
        }) else { throw DesktopCloudError.invalidResponse }
        return Set(snapshot.signalIds)
    }

    func dismissProactiveNote(signalID: String) async throws {
        struct Receipt: Decodable { let ok: Bool; let action: String }
        guard signalID.wholeMatch(of: #/[A-Za-z0-9_-]{1,48}/#) != nil else { throw DesktopCloudError.invalidResponse }
        let path = "/v2/proactive/signals/\(signalID)/feedback?conversationId=\(DesktopCloudDialogueProjection.primaryConversationID)"
        let receipt: Receipt = try decode(await send("POST", path, body: ["action": "archive"]))
        guard receipt.ok, receipt.action == "archive" else { throw DesktopCloudError.invalidResponse }
    }

    func submitDialogue(_ request: DesktopCloudDialogueSubmission, delegation: Bool = false) async throws -> DesktopCloudDialogueReceipt {
        let hasAttachments = request.attachments?.isEmpty == false
        if hasAttachments {
            let (_, features) = try await dialoguePage(conversationID: request.conversationId, after: 0, limit: 1)
            guard features.attachments else { throw DesktopCloudError.server("当前连接不支持对话附件。") }
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        var requested = Self.dialogueHeaders
        let featureHeader = DesktopMessageReactionConstants.dialogueFeaturesHeader
        if delegation && supportsCollabDelivery {
            requested[featureHeader, default: ""] += "," + DesktopCollabDelivery.feature
        }
        let (status, data, headers) = try await sendRawWithHeaders("POST", "/v2/dialogue/messages",
            rawBody: encoder.encode(request), headers: requested)
        if let error = Self.responseError(status: status, data: data) { throw error }
        if hasAttachments {
            let features = DesktopDialogueFeatureSupport.parse(headers.first {
                $0.key.caseInsensitiveCompare(DesktopMessageReactionConstants.dialogueFeaturesHeader) == .orderedSame
            }?.value)
            guard features.attachments else { throw DesktopCloudError.server("云端未确认已接收附件，请核对发送结果。") }
        }
        var receipt: DesktopCloudDialogueReceipt = try decode(data)
        receipt.negotiatedDelivery = delegation && DesktopDialogueFeatureSupport.parse(headers.first {
            $0.key.caseInsensitiveCompare(featureHeader) == .orderedSame
        }?.value).raw.contains(DesktopCollabDelivery.feature)
        return receipt
    }
}

@MainActor @Observable final class DesktopCloudDialogueSession {
    let client: DesktopCloudClient
    let cacheDirectory: URL
    private(set) var conversationID = ""
    let bubbleArrivals = DesktopBubbleArrivals()
    private(set) var projection = DesktopCloudDialogueProjection()
    private(set) var verified = false
    private(set) var refreshing = false
    private(set) var submitting = false
    private var actionError: String?
    private var refreshError: String?
    var error: String? { actionError ?? refreshError }
    var draft = ""
    var reply: DesktopCloudDialogueEvent?
    private var retry: DesktopCloudDialogueSubmission?
    private var selectionVersion = 0
    private var active = true
    let voiceIdentity: (gatewayId: String, deviceId: String)
    var voiceClient: DesktopCloudClient? { active ? client : nil }
    weak var voiceSettings: DesktopSettings?
    private(set) var voiceClips: [String: VoiceClip] = [:]
    @ObservationIgnored private(set) var liveVoiceIDs = Set<String>()
    @ObservationIgnored private var requestedVoice = Set<String>()
    private(set) var failedVoice = Set<String>()

    func displayBody(_ event: DesktopCloudDialogueEvent) -> String {
        // Don't flash the transcript before a pure voice clip has finished resolving.
        event.body(hasClip: !failedVoice.contains(event.id))
    }

    func prepareVoice(_ event: DesktopCloudDialogueEvent) async {
        guard active, !event.isLegacySilentNote, let voice = event.voice, !event.id.isEmpty,
              requestedVoice.insert(event.id).inserted else { return }
        let key = cacheDirectory.lastPathComponent + "/" + event.id
        let attachment = voice.audioAttachmentId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let clip = try? await MacGatewayStore.$shared.withValue(MacGatewayStore(session: self)) {
            try await VoiceMessageTool.resolve(voice.transcript, store: voiceSettings, eventID: key,
                                               attachment: attachment?.isEmpty == false ? attachment : nil)
        }
        guard active else { return }
        let live = liveVoiceIDs.remove(event.id) != nil
        guard let clip else { failedVoice.insert(event.id); return }
        voiceClips[event.id] = clip
        if live, voiceSettings?.automaticSpeech == true {
            voiceSettings?.playNewVoice(clip, route: DesktopVoiceAudioPipeline.detectCoreAudioOutputRoute())
        }
    }

    func proactiveVoiceEvent(_ id: String) -> DesktopCloudDialogueEvent? {
        primaryNotesProjection.messages.first { $0.id == id && $0.voice != nil }
    }
    var onRevoked: (() -> Void)?
    var onProactiveMessage: (() -> Void)?
    var onNotesRestored: ((Set<String>) -> Void)?
    var awaitInitialSoul: (@MainActor () async -> Void)?
    var onSoulRevision: (@MainActor (Int64) async -> Void)?
    var onApprovalEvent: (@MainActor (String, Bool) -> Void)?
    private(set) var historicalConversations: [String: String] = [:]
    private(set) var discovering = false
    private var discoveryCursor: Int64 = 0
    private var primaryNotesProjection = DesktopCloudDialogueProjection()
    private var refreshingPrimaryNotes = false
    private var gapTargets: [String: Int64] = [:]
    var needsCatchUp: Bool { gapTargets[conversationID] != nil }

    // A second SSE can arrive while the preceding HTTP page is in flight.
    private func shouldContinue(_ page: DesktopCloudDialoguePage, id: String, after: Int64, target: Int64?) -> Bool {
        if let latest = gapTargets[id] {
            if page.nextCursor >= latest {
                gapTargets[id] = nil
            } else if page.nextCursor > after || latest != target {
                return true
            }
        }
        return page.items.count >= 100 && page.nextCursor > after
    }
    private static let cacheWriter = DispatchQueue(label: "amber.cloud-dialogue.cache", qos: .utility)
    @ObservationIgnored private var pendingCacheWrites: [String: (UUID, DesktopCloudDialogueProjection, DispatchWorkItem)] = [:]

    var dismissedSignalIds: Set<String> { primaryNotesProjection.dismissedProactiveSignalIds ?? [] }

    var noteViews: [String: DesktopCloudNoteView] { primaryNotesProjection.noteViews ?? [:] }

    /// Projected cloud proactive cards from the live or cached primary dialogue stream, for the Notes wall.
    var proactiveCards: [DesktopProactiveCard] {
        primaryNotesProjection.proactiveCards
    }

    init(client: DesktopCloudClient, connection: DesktopCloudConnection) {
        self.client = client
        voiceIdentity = (connection.gatewayId, connection.deviceId)
        let binding = [connection.gatewayId, connection.fingerprint, connection.deviceId].joined(separator: "\u{0}")
        cacheDirectory = URL.cachesDirectory.appendingPathComponent("Amber/cloud-dialogue")
            .appendingPathComponent(Self.digest(binding), isDirectory: true)
        primaryNotesProjection = cachedProjection(DesktopCloudDialogueProjection.primaryConversationID)
    }
    private static func digest(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }
    private func file(_ id: String) -> URL { cacheDirectory.appendingPathComponent(Self.digest(id) + ".json") }

    func invalidate() {
        active = false
        bubbleArrivals.clear()
        voiceClips.removeAll()
        liveVoiceIDs.removeAll()
        requestedVoice.removeAll()
        failedVoice.removeAll()
        gapTargets.removeAll()
        historicalConversations = [:]
        for (_, _, write) in pendingCacheWrites.values { write.cancel() }
        pendingCacheWrites.removeAll()
        let directory = cacheDirectory
        Self.cacheWriter.sync { try? FileManager.default.removeItem(at: directory) }
        projection = DesktopCloudDialogueProjection()
        primaryNotesProjection = DesktopCloudDialogueProjection()
        draft = ""
        reply = nil
        retry = nil
        verified = false
    }

    func select(_ id: String) {
        guard active, conversationID != id else { return }
        bubbleArrivals.clear()
        selectionVersion += 1
        conversationID = id
        verified = false
        refreshing = false
        submitting = false
        actionError = nil
        refreshError = nil
        draft = ""
        reply = nil
        retry = nil
        projection = cachedProjection(id)
    }

    private func cachedProjection(_ id: String) -> DesktopCloudDialogueProjection {
        if let (_, pending, _) = pendingCacheWrites[id] { return pending }
        guard var cached = try? JSONDecoder().decode(DesktopCloudDialogueProjection.self, from: Data(contentsOf: file(id))),
              cached.timestampVersion == 1 else { return .init() }
        cached.removeSilentNotes()
        return cached
    }

    private func handle(_ failure: Error, duringRefresh: Bool = false) {
        if let cloud = failure as? DesktopCloudError, cloud == .unauthorized {
            onRevoked?()
        } else if !(failure is CancellationError) {
            if duringRefresh { refreshError = failure.localizedDescription }
            else { actionError = failure.localizedDescription }
        }
    }

    private func persist(_ new: DesktopCloudDialogueProjection, id: String, liveEventID: String? = nil) {
        // Fetch live arrivals once. Historical pages materialize lazily on
        // display so opening a connection never synthesizes a whole backlog.
        let previous = conversationID == id ? projection.cursor : primaryNotesProjection.cursor
        for event in new.messages where event.seq > previous && event.voice != nil {
            guard previous > 0 || event.id == liveEventID || liveVoiceIDs.contains(event.id) else { continue }
            Task { [weak self] in await self?.prepareVoice(event) }
        }
        if conversationID == id { projection = new }
        if id == DesktopCloudDialogueProjection.primaryConversationID {
            primaryNotesProjection = new
            if new.messages.contains(where: { $0.seq > previous && $0.kind == "proactive_message" }) {
                onProactiveMessage?()
            }
        }
        pendingCacheWrites[id]?.2.cancel()
        let token = UUID()
        let directory = cacheDirectory, destination = file(id)
        let write = Self.makeCacheWriteWorkItem(
            projection: new,
            directory: directory,
            destination: destination
        ) { [weak self] failed in
            Task { @MainActor [weak self] in
                guard let self, self.pendingCacheWrites[id]?.0 == token else { return }
                self.pendingCacheWrites[id] = nil
                if failed && self.conversationID == id { self.refreshError = "云端对话缓存未能保存。" }
            }
        }
        pendingCacheWrites[id] = (token, new, write)
        Self.cacheWriter.asyncAfter(deadline: .now() + .milliseconds(150), execute: write)
    }

    nonisolated private static func makeCacheWriteWorkItem(
        projection: DesktopCloudDialogueProjection,
        directory: URL,
        destination: URL,
        onComplete: @escaping @Sendable (Bool) -> Void
    ) -> DispatchWorkItem {
        DispatchWorkItem {
            let failed: Bool
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                try JSONEncoder().encode(projection).write(to: destination, options: .atomic)
                failed = false
            } catch {
                failed = true
            }
            onComplete(failed)
        }
    }

    /// The unscoped feed is the authenticated public index. Private messages are fetched only on opening their scope.
    func discoverConversations() async {
        guard active, !discovering else { return }
        discovering = true
        defer { discovering = false }
        do {
            while !Task.isCancelled {
                let (page, _) = try await client.dialoguePage(conversationID: nil, after: discoveryCursor)
                guard active, !Task.isCancelled else { return }
                for event in page.items where event.isUser {
                    if let id = event.conversationId, !id.isEmpty, historicalConversations[id] == nil {
                        historicalConversations[id] = DesktopReplyTo.sanitizedPreview(from: event.text, maxCharacters: 30)
                    }
                }
                guard page.nextCursor > discoveryCursor else { return }
                discoveryCursor = page.nextCursor
                if page.items.count < 100 { break }
            }
        } catch { if active { handle(error) } }
    }

    func refresh() async {
        let id = conversationID, version = selectionVersion
        guard active, !refreshing, !id.isEmpty else { return }
        refreshing = true
        defer { if selectionVersion == version { refreshing = false } }
        var liveRefresh = verified
        do {
            while !Task.isCancelled {
                let previous = projection.cursor
                let target = gapTargets[id]
                let (page, features) = try await client.dialoguePage(conversationID: id, after: previous)
                guard active, selectionVersion == version, !Task.isCancelled else { return }
                var next = projection
                // Replay the authorized scope when a change of server features changes page visibility.
                if previous > 0, next.features != features {
                    liveRefresh = false
                    bubbleArrivals.clear()
                    next = .init()
                    next.features = features
                    persist(next, id: id)
                    continue
                }
                next.features = features
                next.apply(page, conversationID: id)
                if id == DesktopCloudDialogueProjection.primaryConversationID, !page.restoredIDs.isEmpty {
                    onNotesRestored?(page.restoredIDs)
                }
                if next.cursor != previous || next.features != projection.features || next.messages.count != projection.messages.count
                    || next.noteViews != projection.noteViews || next.restoredNotes != projection.restoredNotes || next.dismissedProactiveSignalIds != projection.dismissedProactiveSignalIds {
                    for event in next.messages where event.seq > previous && (event.seq == target || (liveRefresh && target == nil)) {
                        if let origin = event.origin { bubbleArrivals.insert(.cloud(origin)) }
                    }
                    persist(next, id: id)
                }
                for event in page.items where event.seq > previous {
                    if let approvalId = event.approvalId {
                        onApprovalEvent?(approvalId, event.id.hasPrefix("approval-resolved:"))
                    }
                }
                refreshError = nil
                verified = true
                if !shouldContinue(page, id: id, after: previous, target: target) {
                    if let revision = page.soulRevision {
                        await onSoulRevision?(revision)
                        guard active, selectionVersion == version else { return }
                        if gapTargets[id] != nil && gapTargets[id] != target { continue }
                    }
                    break
                }
            }
        } catch { if active, selectionVersion == version { handle(error, duringRefresh: true) } }
    }

    /// Update the notes feed without changing an open cloud conversation or its draft.
    func refreshProactiveCards() async {
        let id = DesktopCloudDialogueProjection.primaryConversationID
        if conversationID == id {
            await refresh()
            return
        }
        guard active, !refreshingPrimaryNotes else { return }
        refreshingPrimaryNotes = true
        defer { refreshingPrimaryNotes = false }
        do {
            var next = primaryNotesProjection
            while !Task.isCancelled {
                let previous = next.cursor
                let target = gapTargets[id]
                let (page, features) = try await client.dialoguePage(conversationID: id, after: previous)
                guard active, conversationID != id, !Task.isCancelled else { return }
                if previous > 0, next.features != features {
                    next = .init()
                    continue
                }
                next.features = features
                next.apply(page, conversationID: id)
                if id == DesktopCloudDialogueProjection.primaryConversationID, !page.restoredIDs.isEmpty {
                    onNotesRestored?(page.restoredIDs)
                }
                if !shouldContinue(page, id: id, after: previous, target: target) { break }
            }
            if !Task.isCancelled,
               next.cursor != primaryNotesProjection.cursor || next.features != primaryNotesProjection.features
                || next.messages.count != primaryNotesProjection.messages.count
                || next.noteViews != primaryNotesProjection.noteViews || next.restoredNotes != primaryNotesProjection.restoredNotes
                || next.dismissedProactiveSignalIds != primaryNotesProjection.dismissedProactiveSignalIds {
                persist(next, id: id)
            }
        } catch {
            if active, (error as? DesktopCloudError) == .unauthorized { onRevoked?() }
        }
    }

    /// Apply contiguous events immediately. Only the scoped REST feed can prove a gap is complete.
    func applySSEDialogueEvent(_ event: DesktopCloudDialogueEvent) {
        guard active else { return }
        let targetConvId = event.conversationId ?? DesktopCloudDialogueProjection.primaryConversationID
        let selected = targetConvId == conversationID
        if selected || targetConvId == DesktopCloudDialogueProjection.primaryConversationID {
            let cursor = selected ? projection.cursor : primaryNotesProjection.cursor
            guard event.seq > cursor else { return }
            // A concurrent refresh may deliver this live voice in its first page.
            if event.voice != nil, !event.isLegacySilentNote, voiceSettings?.automaticSpeech == true,
               !requestedVoice.contains(event.id) {
                liveVoiceIDs.insert(event.id)
            }
            if event.seq - cursor > 1 || (selected ? refreshing : refreshingPrimaryNotes) {
                if !selected, let approvalID = event.approvalId {
                    // Notes-only pagination must not replay historical approval side effects.
                    onApprovalEvent?(approvalID, event.id.hasPrefix("approval-resolved:"))
                }
                gapTargets[targetConvId] = max(gapTargets[targetConvId] ?? 0, event.seq)
                Task { [weak self] in
                    guard let self, self.gapTargets[targetConvId] != nil else { return }
                    if self.conversationID == targetConvId { await self.refresh() }
                    else if targetConvId == DesktopCloudDialogueProjection.primaryConversationID {
                        await self.refreshProactiveCards()
                    }
                }
                return
            }
        }
        let page = DesktopCloudDialoguePage(items: [event], nextCursor: max(event.seq, 0), soulRevision: nil)
        if targetConvId == conversationID {
            var next = projection
            let beforeCursor = next.cursor
            let beforeCount = next.messages.count
            next.apply(page, conversationID: targetConvId)
            if next.cursor != beforeCursor || next.messages.count != beforeCount {
                if let origin = next.messages.last(where: { $0.id == event.id })?.origin {
                    bubbleArrivals.insert(.cloud(origin))
                }
                persist(next, id: targetConvId, liveEventID: event.id)
            }
            verified = true
        } else if targetConvId == DesktopCloudDialogueProjection.primaryConversationID {
            var next = primaryNotesProjection
            next.apply(page, conversationID: targetConvId)
            persist(next, id: targetConvId, liveEventID: event.id)
        }
        if let approvalId = event.approvalId {
            onApprovalEvent?(approvalId, event.id.hasPrefix("approval-resolved:"))
        }
    }

    func send() async {
        let id = conversationID, version = selectionVersion, text = draft
        guard active, verified, !submitting, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        guard reply == nil || (projection.features.replyRef && reply?.origin?.conversationId == id) else {
            actionError = "引用在当前会话中不可用，请取消引用后再发送。"
            return
        }
        let request = retry.flatMap { $0.text == text && $0.replyTo == reply?.origin ? $0 : nil }
            ?? DesktopCloudDialogueSubmission(conversationId: id, text: text, replyTo: reply?.origin)
        retry = request
        submitting = true
        defer { if selectionVersion == version { submitting = false } }
        do {
            await awaitInitialSoul?()
            guard active, selectionVersion == version, !Task.isCancelled else { return }
            let receipt = try await client.submitDialogue(request)
            guard active, selectionVersion == version else { return }
            guard receipt.requestId == request.requestId, !receipt.eventId.isEmpty else { throw DesktopCloudError.invalidResponse }
            retry = nil
            if draft == text && reply?.origin == request.replyTo { draft = ""; reply = nil }
            actionError = nil
            await refresh()
        } catch { if active, selectionVersion == version { handle(error) } }
    }

    func react(_ emoji: String, to event: DesktopCloudDialogueEvent) async {
        let id = conversationID, version = selectionVersion
        guard active, verified, projection.features.reaction, let target = event.origin, target.conversationId == id else { return }
        let current = projection.reactions.reactions(for: target)["user"]?.emoji
        guard !event.isUser || current == emoji else { return }
        do {
            let result = try await client.putMessageReaction(target: target, requestId: UUID().uuidString.lowercased(),
                baseSeq: projection.reactions.currentSeq(for: target), emoji: current == emoji ? nil : emoji)
            guard active, selectionVersion == version, result.resolvedTarget == target else { return }
            var next = projection
            if next.reactions.apply(reactionEventId: result.reactionEventId, target: target, actor: result.actor,
                    emoji: result.emoji, seq: result.seq, updatedAtMs: result.updatedAtMs,
                    sourceLedgerId: target.originLedgerId, allowEqualSeq: result.conflict) {
                persist(next, id: id)
            }
            actionError = result.conflict ? "另一台设备已更新表情，已显示最新状态。" : nil
        } catch { if active, selectionVersion == version { handle(error) } }
    }
}
