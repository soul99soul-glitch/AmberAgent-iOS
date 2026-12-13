import Foundation
@preconcurrency import Shared

/// Trigger point for unified automatic Episode sealing (`ChatViewModel.sealActiveEpisodeIfNeeded`).
enum ChatEpisodeAutoSealTrigger: String, Equatable, Sendable {
    case userSend = "user_send"
    case scheduledWake = "scheduled_wake"
    case botRelay = "bot_relay"
    case conversationOpen = "conversation_open"
}

/// Reason why an active single-stream topic window was sealed into an archived Episode.
enum ChatEpisodeSealReason: String, Codable, Equatable, Sendable {
    /// User explicitly tapped `✦ 新话题` to start a clean active context window.
    case manualNewTopic = "manual_new_topic"
    /// User sent a new message more than 3 hours (`10800s`) after the prior message.
    case idleTimeout = "idle_timeout"
    /// Local calendar date changed and elapsed gap since the prior message is `>= 30` minutes.
    case crossDay = "cross_day"
    /// Active Episode reached `>= 40` effective user-assistant turns.
    case turnThreshold = "turn_threshold"
    /// The active episode reached its token limit for the current conversation pace.
    case tokenThreshold = "token_threshold"
    /// One-shot silent backfill for legacy conversations whose active hot zone exceeded 400 nodes.
    case legacyBackfill = "legacy_backfill"

    /// Whether this seal reason is eligible for silent background memory distillation.
    var allowsBackgroundDistillation: Bool {
        self != .legacyBackfill
    }

    var timelineDividerTitle: String {
        timelineDividerTitle(sealedAtMillis: 0)
    }

    /// Formats the lightweight timeline divider title according to §3.4:
    /// - `manualNewTopic`: `"✦ 新话题 · 前序重点已归档"`
    /// - `idleTimeout` / `crossDay`: lightweight date/time marker (`"今天 HH:mm"` or `"12月7日 周日 21:40"`)
    /// - `turnThreshold` / `tokenThreshold` / `legacyBackfill`: `"前文已归档"`
    func timelineDividerTitle(
        sealedAtMillis: Int64,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> String {
        switch self {
        case .manualNewTopic:
            return "✦ 新话题 · 前序重点已归档"
        case .idleTimeout, .crossDay:
            guard sealedAtMillis > 0 else { return "前文已归档" }
            let date = Date(timeIntervalSince1970: Double(sealedAtMillis) / 1_000.0)
            let components = calendar.dateComponents([.month, .day, .weekday, .hour, .minute], from: date)
            let timeText = String(format: "%02d:%02d", components.hour ?? 0, components.minute ?? 0)
            if calendar.isDate(date, inSameDayAs: now) {
                return "今天 \(timeText)"
            }
            let weekdays = ["周日", "周一", "周二", "周三", "周四", "周五", "周六"]
            let weekdayIndex = max(1, min(7, components.weekday ?? 1)) - 1
            let month = components.month ?? 1
            let day = components.day ?? 1
            return "\(month)月\(day)日 \(weekdays[weekdayIndex]) \(timeText)"
        case .turnThreshold, .tokenThreshold, .legacyBackfill:
            return "前文已归档"
        }
    }
}

/// Lifecycle state of the silent background distillation pass for a sealed Episode.
enum ChatEpisodeDistillationStatus: String, Codable, Equatable, Sendable {
    /// Skipped because the Episode had fewer than 2 substantive Q&A turns, was a legacy backfill, or ran on an execution line.
    case skippedShort = "skipped_short"
    /// Eligible (`>= 2` Q&A turns) and queued/running in background.
    case pending = "pending"
    /// Completed using deterministic local extraction / fallback.
    case completedDeterministic = "completed_deterministic"
    /// Completed using lightweight background model refinement + deduplication.
    case completedModel = "completed_model"
}

/// Durable metadata for one archived topic segment (`Episode`) inside a single-stream conversation.
/// Persisted in SQLite `episodes` table via `SqliteConversationStorage` (without persisting `messageIds`).
struct ChatEpisodeRecord: Codable, Equatable, Identifiable, Sendable {
    /// Sequential per-conversation identifier (e.g., `ep_0001`, `ep_0012`).
    let id: String
    let conversationId: String
    let ordinal: Int
    /// Last visible timeline message ID covered by this Episode; anchors the lightweight timeline divider.
    var afterMessageId: String
    /// Stable SQLite `MessageNode.id` of the first node in this Episode (lowercased UUID string).
    var startNodeId: String
    /// Stable SQLite `MessageNode.id` of the last node in this Episode (lowercased UUID string).
    var endNodeId: String
    /// Stable SQLite `messages.seq` of the first node (`Int64.min` when unresolved).
    var startSeq: Int64
    /// Stable SQLite `messages.seq` of the last node (`Int64.min` when unresolved).
    var endSeq: Int64
    let startMessageId: String
    let endMessageId: String
    /// Transient in-memory message IDs from the sealing slice (NOT persisted to SQLite or JSON).
    /// Retained in memory only for same-session callers (`ChatEpisodeDistiller`, `IOSMemoryCorrection`).
    var messageIds: [String]
    /// Number of completed user-assistant Q&A exchanges in this Episode.
    let turnCount: Int
    let startedAtMillis: Int64
    let sealedAtMillis: Int64
    let sealReason: ChatEpisodeSealReason
    /// Short topic title (`<= 18` chars), e.g., `"Santiago 抚养费争点"`.
    var title: String
    /// High-density 1-line digest preserving key entities, numbers, conclusions, and action items.
    var summary: String
    var distillationStatus: ChatEpisodeDistillationStatus

    private enum CodingKeys: String, CodingKey {
        case id
        case conversationId
        case ordinal
        case afterMessageId
        case startNodeId
        case endNodeId
        case startSeq
        case endSeq
        case startMessageId
        case endMessageId
        case messageIds
        case turnCount
        case startedAtMillis
        case sealedAtMillis
        case sealReason
        case title
        case summary
        case distillationStatus
    }

    init(
        id: String,
        conversationId: String,
        ordinal: Int,
        afterMessageId: String,
        startNodeId: String = "",
        endNodeId: String = "",
        startSeq: Int64 = Int64.min,
        endSeq: Int64 = Int64.min,
        startMessageId: String,
        endMessageId: String,
        messageIds: [String] = [],
        turnCount: Int,
        startedAtMillis: Int64,
        sealedAtMillis: Int64,
        sealReason: ChatEpisodeSealReason,
        title: String,
        summary: String,
        distillationStatus: ChatEpisodeDistillationStatus
    ) {
        self.id = id
        self.conversationId = conversationId
        self.ordinal = ordinal
        self.afterMessageId = afterMessageId
        self.startNodeId = startNodeId
        self.endNodeId = endNodeId
        self.startSeq = startSeq
        self.endSeq = endSeq
        self.startMessageId = startMessageId
        self.endMessageId = endMessageId
        self.messageIds = messageIds
        self.turnCount = turnCount
        self.startedAtMillis = startedAtMillis
        self.sealedAtMillis = sealedAtMillis
        self.sealReason = sealReason
        self.title = title
        self.summary = summary
        self.distillationStatus = distillationStatus
    }

    init(row: ConversationEpisodeRow) {
        self.id = row.episodeId
        self.conversationId = row.conversationId.toHexDashString().lowercased()
        self.ordinal = Int(row.ordinal)
        self.afterMessageId = row.endMessageId
        self.startNodeId = row.startNodeId.toHexDashString().lowercased()
        self.endNodeId = row.endNodeId.toHexDashString().lowercased()
        self.startSeq = row.startSeq
        self.endSeq = row.endSeq
        self.startMessageId = row.startMessageId
        self.endMessageId = row.endMessageId
        self.messageIds = []
        self.turnCount = Int(row.turnCount)
        self.startedAtMillis = row.startedAt
        self.sealedAtMillis = row.sealedAt
        self.sealReason = ChatEpisodeSealReason(rawValue: row.sealReason) ?? .manualNewTopic
        self.title = row.title
        self.summary = row.summary
        self.distillationStatus = ChatEpisodeDistillationStatus(rawValue: row.distillationStatus) ?? .skippedShort
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        conversationId = try container.decode(String.self, forKey: .conversationId)
        ordinal = try container.decode(Int.self, forKey: .ordinal)
        let decodedEndMessageId = try container.decode(String.self, forKey: .endMessageId)
        endMessageId = decodedEndMessageId
        afterMessageId = try container.decodeIfPresent(String.self, forKey: .afterMessageId) ?? decodedEndMessageId
        startNodeId = try container.decodeIfPresent(String.self, forKey: .startNodeId) ?? ""
        endNodeId = try container.decodeIfPresent(String.self, forKey: .endNodeId) ?? ""
        startSeq = try container.decodeIfPresent(Int64.self, forKey: .startSeq) ?? Int64.min
        endSeq = try container.decodeIfPresent(Int64.self, forKey: .endSeq) ?? Int64.min
        startMessageId = try container.decode(String.self, forKey: .startMessageId)
        // Legacy sidecar files may contain `messageIds`; decoded for migration lookup only.
        messageIds = try container.decodeIfPresent([String].self, forKey: .messageIds) ?? []
        turnCount = try container.decode(Int.self, forKey: .turnCount)
        startedAtMillis = try container.decode(Int64.self, forKey: .startedAtMillis)
        sealedAtMillis = try container.decode(Int64.self, forKey: .sealedAtMillis)
        sealReason = try container.decode(ChatEpisodeSealReason.self, forKey: .sealReason)
        title = try container.decode(String.self, forKey: .title)
        summary = try container.decode(String.self, forKey: .summary)
        distillationStatus = try container.decode(ChatEpisodeDistillationStatus.self, forKey: .distillationStatus)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(conversationId, forKey: .conversationId)
        try container.encode(ordinal, forKey: .ordinal)
        try container.encode(afterMessageId, forKey: .afterMessageId)
        try container.encode(startNodeId, forKey: .startNodeId)
        try container.encode(endNodeId, forKey: .endNodeId)
        try container.encode(startSeq, forKey: .startSeq)
        try container.encode(endSeq, forKey: .endSeq)
        try container.encode(startMessageId, forKey: .startMessageId)
        try container.encode(endMessageId, forKey: .endMessageId)
        // Intentionally omit `messageIds` from persistence (§3.1).
        try container.encode(turnCount, forKey: .turnCount)
        try container.encode(startedAtMillis, forKey: .startedAtMillis)
        try container.encode(sealedAtMillis, forKey: .sealedAtMillis)
        try container.encode(sealReason, forKey: .sealReason)
        try container.encode(title, forKey: .title)
        try container.encode(summary, forKey: .summary)
        try container.encode(distillationStatus, forKey: .distillationStatus)
    }

    var hasValidSeqRange: Bool {
        startSeq != Int64.min && endSeq != Int64.min && endSeq >= startSeq
    }

    func toEpisodeRow(conversationUuid: KotlinUuid) -> ConversationEpisodeRow? {
        let startNodeUuid = Self.parseUuid(startNodeId)
            ?? Self.parseUuid(startMessageId)
            ?? KotlinUuid.companion.random()
        let endNodeUuid = Self.parseUuid(endNodeId)
            ?? Self.parseUuid(endMessageId)
            ?? startNodeUuid
        let resolvedStartSeq = startSeq == Int64.min ? 0 : startSeq
        let resolvedEndSeq = endSeq == Int64.min ? resolvedStartSeq : max(resolvedStartSeq, endSeq)
        return ConversationEpisodeRow(
            conversationId: conversationUuid,
            episodeId: id,
            ordinal: Int32(ordinal),
            startNodeId: startNodeUuid,
            endNodeId: endNodeUuid,
            startSeq: resolvedStartSeq,
            endSeq: resolvedEndSeq,
            startMessageId: startMessageId,
            endMessageId: endMessageId,
            turnCount: Int32(turnCount),
            startedAt: startedAtMillis,
            sealedAt: sealedAtMillis,
            sealReason: sealReason.rawValue,
            title: title,
            summary: summary,
            distillationStatus: distillationStatus.rawValue
        )
    }

    private static func parseUuid(_ raw: String) -> KotlinUuid? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, UUID(uuidString: trimmed) != nil else { return nil }
        return KotlinUuid.companion.parse(uuidString: trimmed.lowercased())
    }

    static func formatEpisodeId(ordinal: Int) -> String {
        String(format: "ep_%04d", max(1, ordinal))
    }

    var minimumSubstantiveTurnsMet: Bool {
        turnCount >= ChatEpisodeConstants.minTurnsForBackgroundDistillation
    }

    /// Formats `MM-dd HH:mm` in local wall-clock time for the `Recent Episodes Index`.
    func formattedTimestamp(calendar: Calendar = .current) -> String {
        let referenceMillis = sealedAtMillis > 0 ? sealedAtMillis : startedAtMillis
        guard referenceMillis > 0 else { return "近期" }
        let date = Date(timeIntervalSince1970: Double(referenceMillis) / 1_000.0)
        let components = calendar.dateComponents([.month, .day, .hour, .minute], from: date)
        return String(
            format: "%02d-%02d %02d:%02d",
            components.month ?? 1,
            components.day ?? 1,
            components.hour ?? 0,
            components.minute ?? 0
        )
    }

    /// Single-line index entry: `- [ep_0012 · 11-04 07:25] 标题：摘要`
    func indexLine(maxSummaryChars: Int = ChatEpisodeConstants.defaultIndexSummaryMaxChars) -> String {
        let stamp = formattedTimestamp()
        let cleanTitle = ChatEpisodeTextNormalizer.singleLine(title, maxChars: ChatEpisodeConstants.maxTitleChars)
        let cleanSummary = ChatEpisodeTextNormalizer.singleLine(summary, maxChars: maxSummaryChars)
        let body: String
        if cleanTitle.isEmpty {
            body = cleanSummary.isEmpty ? "已归档历史片段" : cleanSummary
        } else if cleanSummary.isEmpty || cleanSummary == cleanTitle {
            body = cleanTitle
        } else if cleanSummary.hasPrefix(cleanTitle) {
            body = cleanSummary
        } else {
            body = "\(cleanTitle)：\(cleanSummary)"
        }
        return "- [\(id) · \(stamp)] \(body)"
    }
}

/// In-memory per-conversation Episode ledger (and legacy JSON sidecar decoder for one-time SQLite migration).
struct ChatEpisodeLedger: Codable, Equatable, Sendable {
    var version: Int = 1
    let conversationId: String
    var nextOrdinal: Int
    var episodes: [ChatEpisodeRecord]
    /// Exact epoch-millisecond timestamps recorded when messages are appended/completed (persisted in SQLite `message_timestamps`).
    var messageTimestampsMillis: [String: Int64]

    init(
        conversationId: String,
        nextOrdinal: Int = 1,
        episodes: [ChatEpisodeRecord] = [],
        messageTimestampsMillis: [String: Int64] = [:]
    ) {
        self.version = 1
        self.conversationId = conversationId
        self.nextOrdinal = max(1, nextOrdinal)
        self.episodes = episodes
        self.messageTimestampsMillis = messageTimestampsMillis
    }
}

enum ChatEpisodeConstants {
    /// Automatic Episode split threshold: 3 hours (`10800` seconds).
    static let idleTimeoutSeconds: TimeInterval = 3 * 3_600
    static let idleTimeoutMillis: Int64 = Int64(idleTimeoutSeconds * 1_000)
    /// Minimum elapsed gap across a local calendar day boundary to trigger `crossDay` split (`30` minutes).
    static let crossDayMinGapSeconds: TimeInterval = 30 * 60
    static let crossDayMinGapMillis: Int64 = Int64(crossDayMinGapSeconds * 1_000)
    /// Effective Q&A turn threshold triggering automatic sealing across all conversations (including dedicated & execution lines).
    static let turnThreshold: Int = 40
    /// Continuous follow-ups only seal under pressure from the actual model window.
    static let activeDiscussionGapMillis: Int64 = 30 * 60 * 1_000
    static let maxTokenThreshold = 120_000
    static let tokenThresholdCompactionRatio = 0.65
    static let activeTokenCompactionRatio = 0.75
    /// Node count threshold on open that triggers one-shot silent `legacyBackfill` archival.
    static let legacyBackfillNodeThreshold: Int = 400
    /// Number of trailing effective turns retained in the active hot zone when running `legacyBackfill`.
    static let legacyBackfillKeepRecentTurns: Int = 40
    /// Fallback node count retained when a >400-node legacy hot zone has fewer than 40 completed turns.
    static let legacyBackfillFallbackKeepNodes: Int = 80
    /// Default SQLite message `seq` stride (`ConversationSqlSchema.SEQ_STRIDE`).
    static let seqStride: Int64 = 1_024
    /// Minimum substantive Q&A exchanges required to trigger background memory distillation.
    static let minTurnsForBackgroundDistillation: Int = 2
    /// Maximum number of most recent sealed Episodes surfaced in the resident system prompt index.
    static let maxRecentEpisodesInIndex: Int = 8
    /// Strict token ceiling for the resident `Recent Episodes Index` block.
    static let maxRecentEpisodesIndexTokens: Int = 300
    static let maxTitleChars: Int = 18
    static let defaultIndexSummaryMaxChars: Int = 56
    static let recallToolName: String = "episode_recall"
    /// Canonical notification name observed by `ProactiveInsightSignalBridge` when a normal Episode seals.
    static let proactiveEpisodeSealedNotificationName = Notification.Name.amberEpisodeSealedForProactive
    static let proactiveFollowupWindowMillis: Int64 = 24 * 3_600_000
}

enum ChatEpisodeTextNormalizer {
    static func singleLine(_ raw: String, maxChars: Int) -> String {
        guard maxChars > 0 else { return "" }
        let redacted = IOSContextCompactionFidelity.redactCredentials(raw)
        let collapsed = redacted
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard collapsed.count > maxChars else { return collapsed }
        if maxChars <= 1 {
            return String(collapsed.prefix(maxChars))
        }
        return String(collapsed.prefix(maxChars - 1)).trimmingCharacters(in: .whitespaces) + "…"
    }

    /// Converts a KMP `Kotlinx_datetimeLocalDateTime` (stored in local device wall-clock time) to epoch millis.
    static func epochMillis(from localDateTime: Kotlinx_datetimeLocalDateTime, calendar: Calendar = .current) -> Int64? {
        var components = DateComponents()
        components.calendar = calendar
        components.timeZone = calendar.timeZone
        components.year = Int(localDateTime.year)
        components.month = Int(localDateTime.month.ordinal) + 1
        components.day = Int(localDateTime.day)
        components.hour = Int(localDateTime.hour)
        components.minute = Int(localDateTime.minute)
        components.second = Int(localDateTime.second)
        components.nanosecond = Int(localDateTime.nanosecond)
        guard let date = calendar.date(from: components) else { return nil }
        return Int64(date.timeIntervalSince1970 * 1_000.0)
    }

    static func mailboxBody(of message: UIMessage) -> String? {
        let rendered = message.parts
            .compactMap { $0 as? UIMessagePart.Text }
            .map { IOSSubAgentOutputProjection.userFacingMailboxDisplayText(part: $0).trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
        return rendered.isEmpty ? nil : rendered
    }

    static func searchTokens(in text: String) -> Set<String> {
        let lowered = text.lowercased()
        guard let regex = try? NSRegularExpression(pattern: #"[a-z0-9_.\-]{2,}|[\u4e00-\u9fff]{2,}"#) else {
            return []
        }
        let nsRange = NSRange(lowered.startIndex..<lowered.endIndex, in: lowered)
        var tokens = Set<String>()
        for match in regex.matches(in: lowered, range: nsRange) {
            guard let range = Range(match.range, in: lowered) else { continue }
            let chunk = String(lowered[range])
            if chunk.unicodeScalars.first.map({ $0.value >= 0x4E00 && $0.value <= 0x9FFF }) == true {
                let chars = Array(chunk)
                if chars.count <= 3 {
                    tokens.insert(chunk)
                } else {
                    for idx in 0..<(chars.count - 1) {
                        tokens.insert(String([chars[idx], chars[idx + 1]]))
                    }
                }
            } else {
                tokens.insert(chunk)
            }
        }
        return tokens
    }
}
