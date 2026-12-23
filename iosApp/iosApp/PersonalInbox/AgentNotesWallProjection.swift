import Foundation

struct NotesWallEntry: Identifiable, Equatable {
    let id: String
    let rawId: String
    let isCloudCard: Bool
    let authorBotId: String?
    let authorName: String
    let authorAvatarEmoji: String?
    let isMainPersona: Bool
    let title: String
    let body: String
    let createdAtMs: Int64
    let conversationId: String?
    let pinned: Bool
    let read: Bool
    let sourceKind: AgentNoteSourceKind
    let category: AgentNoteCategory?
    let cloudEvent: MacGatewayCloudDialogueEvent?

    init(
        id: String,
        rawId: String,
        isCloudCard: Bool,
        authorBotId: String?,
        authorName: String,
        authorAvatarEmoji: String?,
        isMainPersona: Bool,
        title: String,
        body: String,
        createdAtMs: Int64,
        conversationId: String?,
        pinned: Bool,
        read: Bool,
        sourceKind: AgentNoteSourceKind,
        category: AgentNoteCategory? = nil,
        cloudEvent: MacGatewayCloudDialogueEvent?
    ) {
        self.id = id
        self.rawId = rawId
        self.isCloudCard = isCloudCard
        self.authorBotId = authorBotId
        self.authorName = authorName
        self.authorAvatarEmoji = authorAvatarEmoji
        self.isMainPersona = isMainPersona
        self.title = title
        self.body = body
        self.createdAtMs = createdAtMs
        self.conversationId = conversationId
        self.pinned = pinned
        self.read = read
        self.sourceKind = sourceKind
        self.category = category
        self.cloudEvent = cloudEvent
    }

    var followupSourceLabel: String? {
        guard cloudEvent?.isWallEligibleFollowup == true else { return nil }
        let label = cloudEvent?.proactive?.sourceLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        switch label {
        case "帮你补上", "新闻后续": return label
        default: return nil
        }
    }

    var sourceBadgeLabel: String? {
        if let followup = followupSourceLabel { return followup }
        if let rawLabel = cloudEvent?.proactive?.sourceLabel.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawLabel.isEmpty {
            switch rawLabel {
            case "洞察留言", "主动关怀", "待办提醒", "日程提醒", "日程冲突", "网页监控", "邮件跟进", "晨报", "自设提醒":
                return rawLabel
            default:
                break
            }
        }
        if let category {
            return category.displayBadge
        }
        return nil
    }

    var continueInChatPrompt: String {
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanBody = AgentNoteMarkdownFormatter.stripMarkdownSyntax(
            AgentNoteMarkdownFormatter.sanitizeNoteBody(body)
        )
        .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        .trimmingCharacters(in: .whitespacesAndNewlines)
        let brief = cleanBody.count > 120 ? String(cleanBody.prefix(119)) + "…" : cleanBody
        if !cleanTitle.isEmpty, !brief.isEmpty, brief != cleanTitle {
            return "关于「\(cleanTitle)」（\(brief)），我想接着聊聊："
        }
        if !cleanTitle.isEmpty {
            return "关于「\(cleanTitle)」，我想接着聊聊："
        }
        if !brief.isEmpty {
            return "关于这条动态「\(brief)」，我想接着聊聊："
        }
        return "接着聊聊刚才这条动态："
    }
}

struct NotesWallProjection: Equatable {
    let focusNote: NotesWallEntry?
    let gridNotes: [NotesWallEntry]
    let unreadCount: Int

    var isEmpty: Bool {
        focusNote == nullCheck && gridNotes.isEmpty
    }

    private var nullCheck: NotesWallEntry? { nil }

    func findById(_ id: String?) -> NotesWallEntry? {
        guard let id else { return nil }
        if focusNote?.id == id { return focusNote }
        return gridNotes.first { $0.id == id }
    }
}

enum AgentNotesWallBuilder {
    private nonisolated static func validConvId(_ raw: String?) -> String? {
        guard let clean = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !clean.isEmpty else {
            return nil
        }
        return UUID(uuidString: clean) != nil ? clean.lowercased() : nil
    }

    private nonisolated static let legacyPrepCardTTLMs: Int64 = 2 * 3_600_000
    nonisolated static let insightCardRetentionMs: Int64 = 72 * 3_600_000
    private nonisolated static let cloudCardMaxAgeMs: Int64 = 7 * 86_400_000
    nonisolated static let maxGridNotes = 12

    nonisolated static func isInsightCloudCard(_ meta: MacGatewayCloudProactiveMeta?) -> Bool {
        guard let meta else { return false }
        let label = meta.sourceLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        if label == "洞察留言" || label == "主动关怀" {
            return true
        }
        let category = meta.category.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        if category == "PROACTIVE_INSIGHT" || category == "INSIGHT_CHECKIN" || category == "CARE_CHECKIN" {
            return true
        }
        return meta.topicKey.hasPrefix("insight:") || meta.topicKey.hasPrefix("care:")
    }

    /// Projects persisted agent notes (local wake/cron/heartbeat + `leave_note`) and Cloud Proactive
    /// messages into a unified, warm human-readable Notes wall:
    /// - Promotes the top pinned or unread note to `focusNote` (full-width editorial postcard)
    /// - Flows remaining notes in `gridNotes` (2-column staggered sticky-note wall)
    /// - Strictly excludes archived / dismissed items and strips raw Markdown / UUID noise from titles
    static func buildProjection(
        notesState: AgentNotesState,
        cloudProactiveEvents: [MacGatewayCloudDialogueEvent] = [],
        silentNotes: [CloudSilentNote] = [],
        cloudProactiveFeedbackBySignalId: [String: CloudProactiveFeedbackAction] = [:],
        mainConversationId: String = "",
        mainPersonaName: String = AgentSoulStore.defaultDisplayName,
        specialistBots: [SpecialistBot] = [],
        nowMs: Int64 = Int64((Date().timeIntervalSince1970 * 1_000).rounded())
    ) -> NotesWallProjection {
        let resolvedMainName = mainPersonaName.trimmingCharacters(in: .whitespacesAndNewlines).nilIfBlank
            ?? AgentSoulStore.defaultDisplayName
        let botsById = Dictionary(uniqueKeysWithValues: specialistBots.map { ($0.id, $0) })
        let archivedCloudSet = notesState.archivedCloudSignalSet
        let pinnedCloudSet = notesState.pinnedCloudSignalSet
        let readCloudSet = notesState.readCloudSignalSet
        let validMainConvId = validConvId(mainConversationId)

        var allEntries: [NotesWallEntry] = []

        // 1. Persisted on-device notes (wake/cron/heartbeat/leave_note).
        for note in notesState.notes {
            guard !note.archived else { continue }
            let cleanBody = AgentNoteMarkdownFormatter.sanitizeNoteBody(note.body)
            let strippedTitle = AgentNoteMarkdownFormatter.stripMarkdownSyntax(
                AgentNoteMarkdownFormatter.sanitizeNoteBody(note.title)
            )
            let fallbackTitle = AgentNoteMarkdownFormatter.stripMarkdownSyntax(
                cleanBody.components(separatedBy: .newlines).first ?? ""
            )
            let cleanTitle = strippedTitle.isEmpty ? fallbackTitle : strippedTitle
            guard !cleanTitle.isEmpty || !cleanBody.isEmpty else { continue }

            let liveBot = note.authorBotId.flatMap { botsById[$0] }
            let authorName: String = {
                if let liveBot { return liveBot.name }
                if note.isMainPersona { return resolvedMainName }
                return note.authorName.trimmingCharacters(in: .whitespacesAndNewlines).nilIfBlank ?? resolvedMainName
            }()
            let authorEmoji: String? = {
                if let liveBot { return liveBot.avatarEmoji }
                if !note.isMainPersona {
                    return note.authorAvatarEmoji?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfBlank
                        ?? SpecialistBotStore.defaultAvatarEmoji
                }
                return nil
            }()

            allEntries.append(
                NotesWallEntry(
                    id: "note:\(note.id)",
                    rawId: note.id,
                    isCloudCard: false,
                    authorBotId: liveBot?.id ?? note.authorBotId,
                    authorName: authorName,
                    authorAvatarEmoji: authorEmoji,
                    isMainPersona: note.isMainPersona && liveBot == nullBot,
                    title: cleanTitle,
                    body: note.body,
                    createdAtMs: note.createdAtMs,
                    conversationId: validConvId(note.conversationId) ?? liveBot?.conversationId ?? validMainConvId,
                    pinned: note.pinned,
                    read: note.read,
                    sourceKind: note.sourceKind,
                    category: note.category,
                    cloudEvent: nil
                )
            )
        }

        // 2. Cloud Proactive cards projected directly onto the wall (deduplicated by signalId, latest wins).
        var latestBySignalId: [String: MacGatewayCloudDialogueEvent] = [:]
        var orderedSignalIds: [String] = []
        for event in cloudProactiveEvents where event.kind == .proactiveMessage && !event.isLegacySilentNote {
            let signalId = event.proactiveSignalId?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfBlank
                ?? event.id.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !signalId.isEmpty else { continue }
            if latestBySignalId[signalId] == nil {
                orderedSignalIds.append(signalId)
            }
            latestBySignalId[signalId] = event
        }

        for signalId in orderedSignalIds {
            guard let event = latestBySignalId[signalId] else { continue }
            if archivedCloudSet.contains(signalId) { continue }
            if let feedback = cloudProactiveFeedbackBySignalId[signalId],
               feedback == .dismiss || feedback == .muteTopic {
                continue
            }

            let rawMetaTitle = event.proactive?.title ?? ""
            let cleanTitle = AgentNoteMarkdownFormatter.stripMarkdownSyntax(
                AgentNoteMarkdownFormatter.sanitizeNoteBody(rawMetaTitle)
            ).nilIfBlank ?? "主动发现"

            let isRead = cloudProactiveFeedbackBySignalId[signalId] != nil || readCloudSet.contains(signalId)
            let isPinned = pinnedCloudSet.contains(signalId)
            let createdAtMs: Int64 = {
                if let created = event.createdAtMs, created > 0 { return created }
                if let updated = event.updatedAtMs, updated > 0 { return updated }
                return 0
            }()

            if !isPinned {
                let isInsight = Self.isInsightCloudCard(event.proactive)
                if isInsight {
                    let floorExpiry = createdAtMs > 0 ? createdAtMs + insightCardRetentionMs : nil
                    if let expiresAtMs = event.proactive?.expiresAtMs {
                        let effectiveExpiry = floorExpiry.map { max(expiresAtMs, $0) } ?? expiresAtMs
                        if nowMs >= effectiveExpiry { continue }
                    } else if let floorExpiry, nowMs >= floorExpiry {
                        continue
                    }
                } else if let expiresAtMs = event.proactive?.expiresAtMs {
                    if nowMs >= expiresAtMs { continue }
                } else if let topicKey = event.proactive?.topicKey,
                          topicKey.hasPrefix("prep:event:"),
                          createdAtMs > 0,
                          nowMs > createdAtMs + legacyPrepCardTTLMs {
                    continue
                }
                if createdAtMs > 0, nowMs > createdAtMs + cloudCardMaxAgeMs {
                    continue
                }
            }

            allEntries.append(
                NotesWallEntry(
                    id: "cloud:\(signalId)",
                    rawId: signalId,
                    isCloudCard: true,
                    authorBotId: nil,
                    authorName: resolvedMainName,
                    authorAvatarEmoji: nil,
                    isMainPersona: true,
                    title: cleanTitle,
                    body: event.text,
                    createdAtMs: createdAtMs,
                    conversationId: validConvId(event.conversationId) ?? validMainConvId,
                    pinned: isPinned,
                    read: isRead,
                    sourceKind: .cloudProactive,
                    cloudEvent: event
                )
            )
        }

        // Silent notes have no dialogue event, reaction target or unread alert.
        var seen = Set(orderedSignalIds)
        for note in silentNotes.sorted(by: { $0.recordedAtEpochMs > $1.recordedAtEpochMs }) {
            let id = note.signalId.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !id.isEmpty, note.isPrivate != true, !archivedCloudSet.contains(id),
                  cloudProactiveFeedbackBySignalId[id] != .dismiss, cloudProactiveFeedbackBySignalId[id] != .muteTopic,
                  seen.insert(id).inserted else { continue }
            allEntries.append(NotesWallEntry(
                id: "cloud:\(id)", rawId: id, isCloudCard: true, authorBotId: nil, authorName: resolvedMainName,
                authorAvatarEmoji: nil, isMainPersona: true, title: note.title, body: note.summary,
                createdAtMs: note.recordedAtEpochMs, conversationId: validMainConvId,
                pinned: pinnedCloudSet.contains(id), read: true, sourceKind: .cloudProactive, cloudEvent: nil
            ))
        }

        let sorted = allEntries.sorted { lhs, rhs in
            if lhs.pinned != rhs.pinned { return lhs.pinned && !rhs.pinned }
            if lhs.read != rhs.read { return !lhs.read && rhs.read }
            if lhs.createdAtMs != rhs.createdAtMs { return lhs.createdAtMs > rhs.createdAtMs }
            let lhsSeq = lhs.cloudEvent?.seq ?? 0
            let rhsSeq = rhs.cloudEvent?.seq ?? 0
            if lhsSeq != rhsSeq { return lhsSeq > rhsSeq }
            return lhs.id < rhs.id
        }

        let deduplicated = collapseNearDuplicateInsights(sorted)

        let focusIndex = deduplicated.firstIndex { $0.pinned || !$0.read }
        let focusNote = focusIndex.map { deduplicated[$0] }
        let remainingNotes: [NotesWallEntry]
        if let focusIndex {
            remainingNotes = deduplicated.enumerated().compactMap { $0.offset == focusIndex ? nil : $0.element }
        } else {
            remainingNotes = deduplicated
        }
        let gridNotes = Array(remainingNotes.prefix(maxGridNotes))
        let displayedUnreadCount = (focusNote.map { $0.read ? 0 : 1 } ?? 0)
            + gridNotes.filter { !$0.read }.count

        return NotesWallProjection(
            focusNote: focusNote,
            gridNotes: gridNotes,
            unreadCount: displayedUnreadCount
        )
    }

    private nonisolated static func isInsightLikeEntry(_ entry: NotesWallEntry) -> Bool {
        if entry.category == .insight { return true }
        if isInsightCloudCard(entry.cloudEvent?.proactive) { return true }
        let badge = entry.sourceBadgeLabel
        return badge == "洞察留言" || badge == "主动关怀"
    }

    /// Collapses near-duplicate insight/care cards within the 72h retention window while preserving
    /// the higher-priority winner (pinned > unread > newer) and never collapsing pinned cards or non-insight items.
    private nonisolated static func collapseNearDuplicateInsights(_ sorted: [NotesWallEntry]) -> [NotesWallEntry] {
        var kept: [NotesWallEntry] = []
        kept.reserveCapacity(sorted.count)
        for candidate in sorted {
            guard !candidate.pinned, isInsightLikeEntry(candidate) else {
                kept.append(candidate)
                continue
            }
            let hasNewerOrHigherPriorityDuplicate = kept.contains { existing in
                guard isInsightLikeEntry(existing) else { return false }
                let timeDelta = abs(existing.createdAtMs - candidate.createdAtMs)
                guard existing.createdAtMs == 0 || candidate.createdAtMs == 0 || timeDelta < insightCardRetentionMs else {
                    return false
                }
                return AgentNotesStore.isNearDuplicateContent(
                    lhsTitle: existing.title,
                    lhsBody: existing.body,
                    rhsTitle: candidate.title,
                    rhsBody: candidate.body
                )
            }
            if !hasNewerOrHigherPriorityDuplicate {
                kept.append(candidate)
            }
        }
        return kept
    }

    private nonisolated static var nullBot: SpecialistBot? { nil }

    private struct LiveProjectionCacheKey: Equatable {
        let notesStoreID: ObjectIdentifier
        let notesRevision: Int
        let gatewayID: ObjectIdentifier
        let cloudDialogueCount: Int
        let cloudDialogueSignature: Int
        let cloudFollowupCount: Int
        let cloudFollowupSignature: Int
        let silentNotes: [CloudSilentNote]
        let mainConversationId: String
        let mainPersonaName: String
        let specialistBotsSignature: Int
        let minuteBucket: Int64
    }

    @MainActor
    private static var cachedLiveProjection: (key: LiveProjectionCacheKey, value: NotesWallProjection)?

    @MainActor
    static func clearLiveProjectionCache() {
        cachedLiveProjection = nil
    }

    private nonisolated static func cloudEventsSignature(_ events: [MacGatewayCloudDialogueEvent]) -> Int {
        var hasher = Hasher()
        hasher.combine(events.count)
        for event in events where event.kind == .proactiveMessage {
            hasher.combine(event.id)
            hasher.combine(event.proactiveSignalId)
            hasher.combine(event.updatedAtMs)
            hasher.combine(event.seq)
            hasher.combine(event.text.utf8.count)
        }
        return hasher.finalize()
    }

    @MainActor
    static func liveProjection(
        notesStore: AgentNotesStore = .shared,
        gateway: MacGatewayStore = .shared,
        agentSoulStore: AgentSoulStore = .shared,
        specialistBotStore: SpecialistBotStore = .shared
    ) -> NotesWallProjection {
        let cloudSlot = gateway.slot(for: .cloud)
        let dialogueEvents = cloudSlot.cloudDialogueEvents
        let followupEvents = cloudSlot.cloudWallFollowupEvents
        let silentNotes = gateway === MacGatewayStore.shared ? CloudProactiveStore.shared.silentNotes : []
        let mainConversationId = specialistBotStore.mainConversationId ?? ""
        let mainPersonaName = agentSoulStore.displayName
        let bots = specialistBotStore.bots
        var botsHasher = Hasher()
        botsHasher.combine(bots.count)
        for bot in bots {
            botsHasher.combine(bot.id)
            botsHasher.combine(bot.name)
            botsHasher.combine(bot.avatarEmoji)
            botsHasher.combine(bot.conversationId)
        }
        let nowMs = Int64((Date().timeIntervalSince1970 * 1_000).rounded())
        let key = LiveProjectionCacheKey(
            notesStoreID: ObjectIdentifier(notesStore),
            notesRevision: notesStore.revision,
            gatewayID: ObjectIdentifier(gateway),
            cloudDialogueCount: dialogueEvents.count,
            cloudDialogueSignature: cloudEventsSignature(dialogueEvents),
            cloudFollowupCount: followupEvents.count,
            cloudFollowupSignature: cloudEventsSignature(followupEvents),
            silentNotes: silentNotes,
            mainConversationId: mainConversationId,
            mainPersonaName: mainPersonaName,
            specialistBotsSignature: botsHasher.finalize(),
            minuteBucket: nowMs / 60_000
        )
        if let cached = cachedLiveProjection, cached.key == key {
            return cached.value
        }
        let built = buildProjection(
            notesState: notesStore.state,
            cloudProactiveEvents: dialogueEvents + followupEvents,
            silentNotes: silentNotes,
            mainConversationId: mainConversationId,
            mainPersonaName: mainPersonaName,
            specialistBots: bots,
            nowMs: nowMs
        )
        cachedLiveProjection = (key, built)
        return built
    }
}
