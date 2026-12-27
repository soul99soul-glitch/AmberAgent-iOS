import Foundation
import Observation
import os

private let agentNotesLogger = Logger(subsystem: "app.amber.ios", category: "AgentNotesStore")

enum AgentNoteSourceKind: String, Codable, Equatable, CaseIterable, Sendable {
    case cron = "cron"
    case heartbeat = "heartbeat"
    case cloudProactive = "cloud_proactive"
    case botNote = "bot_note"

    var wireValue: String { rawValue }
}

enum AgentNoteCategory: String, Codable, Equatable, CaseIterable, Sendable {
    case insight = "insight"
    case followup = "followup"
    case reminder = "reminder"
    case discovery = "discovery"

    var wireValue: String { rawValue }

    var displayBadge: String {
        switch self {
        case .insight: return "洞察留言"
        case .followup: return "主动跟进"
        case .reminder: return "关键提醒"
        case .discovery: return "新发现"
        }
    }

    static func parse(_ raw: String?) -> AgentNoteCategory? {
        guard let normalized = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !normalized.isEmpty else {
            return nil
        }
        return AgentNoteCategory(rawValue: normalized)
    }
}

struct AgentNoteItem: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var authorBotId: String? = nil
    var authorName: String
    var authorAvatarEmoji: String? = nil
    var isMainPersona: Bool = true
    var title: String
    var body: String
    var createdAtMs: Int64 = 0
    var conversationId: String? = nil
    var pinned: Bool = false
    var read: Bool = false
    var archived: Bool = false
    var sourceKind: AgentNoteSourceKind = .botNote
    var dedupKey: String? = nil
    var category: AgentNoteCategory? = nil
    var isUserRequested: Bool = false

    init(
        id: String,
        authorBotId: String? = nil,
        authorName: String,
        authorAvatarEmoji: String? = nil,
        isMainPersona: Bool = true,
        title: String,
        body: String,
        createdAtMs: Int64 = 0,
        conversationId: String? = nil,
        pinned: Bool = false,
        read: Bool = false,
        archived: Bool = false,
        sourceKind: AgentNoteSourceKind = .botNote,
        dedupKey: String? = nil,
        category: AgentNoteCategory? = nil,
        isUserRequested: Bool = false
    ) {
        self.id = id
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
        self.archived = archived
        self.sourceKind = sourceKind
        self.dedupKey = dedupKey
        self.category = category
        self.isUserRequested = isUserRequested
    }

    private enum CodingKeys: String, CodingKey {
        case id, authorBotId, authorName, authorAvatarEmoji, isMainPersona
        case title, body, createdAtMs, conversationId, pinned, read, archived, sourceKind
        case dedupKey, category, isUserRequested
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        authorBotId = try container.decodeIfPresent(String.self, forKey: .authorBotId)
        authorName = try container.decodeIfPresent(String.self, forKey: .authorName) ?? AgentSoulStore.defaultDisplayName
        authorAvatarEmoji = try container.decodeIfPresent(String.self, forKey: .authorAvatarEmoji)
        isMainPersona = try container.decodeIfPresent(Bool.self, forKey: .isMainPersona) ?? true
        title = try container.decodeIfPresent(String.self, forKey: .title) ?? ""
        body = try container.decodeIfPresent(String.self, forKey: .body) ?? ""
        createdAtMs = try container.decodeIfPresent(Int64.self, forKey: .createdAtMs) ?? 0
        conversationId = try container.decodeIfPresent(String.self, forKey: .conversationId)
        pinned = try container.decodeIfPresent(Bool.self, forKey: .pinned) ?? false
        read = try container.decodeIfPresent(Bool.self, forKey: .read) ?? false
        archived = try container.decodeIfPresent(Bool.self, forKey: .archived) ?? false
        sourceKind = try container.decodeIfPresent(AgentNoteSourceKind.self, forKey: .sourceKind) ?? .botNote
        dedupKey = try container.decodeIfPresent(String.self, forKey: .dedupKey)
        category = try container.decodeIfPresent(AgentNoteCategory.self, forKey: .category)
        isUserRequested = try container.decodeIfPresent(Bool.self, forKey: .isUserRequested) ?? false
    }
}

struct AgentNotesState: Equatable, Sendable {
    var notes: [AgentNoteItem] = []
    var archivedNoteIds: Set<String> = []
    var pinnedCloudSignalIds: [String] = []
    var readCloudSignalIds: [String] = []
    var archivedCloudSignalIds: [String] = []

    var pinnedCloudSignalSet: Set<String> { Set(pinnedCloudSignalIds) }
    var readCloudSignalSet: Set<String> { Set(readCloudSignalIds) }
    var archivedCloudSignalSet: Set<String> { Set(archivedCloudSignalIds) }
}

private struct PersistedAgentNotesEnvelope: Codable {
    var version: Int = 1
    var notes: [AgentNoteItem] = []
    var pinnedCloudSignalIds: [String] = []
    var readCloudSignalIds: [String] = []
    var archivedCloudSignalIds: [String] = []
    var archivedNoteIds: [String]?
}

enum AgentNotesStoreError: LocalizedError, Equatable {
    case emptyContent
    case duplicateNote(existingId: String, reason: String)
    case dailyQuotaExceeded(limit: Int)
    case storageWriteFailed(String)

    var errorDescription: String? {
        switch self {
        case .emptyContent:
            return "便签标题与内容不能为空"
        case .duplicateNote:
            return "72 小时内已存在相同或高度相似的便签，已自动去重跳过"
        case .dailyQuotaExceeded(let limit):
            return "今日自动留言已达上限（\(limit) 条/天），为避免打扰已跳过"
        case .storageWriteFailed(let detail):
            return "保存便签失败：\(detail)"
        }
    }
}

/// Atomic JSON file-backed store for the "动态" sticky-note wall.
/// Persists agent-authored notes (from local scheduled/wake runs and `leave_note`) plus local
/// read / pin / archive overrides for projected Cloud Proactive cards so archived items never
/// resurrect across restarts.
@MainActor
@Observable
final class AgentNotesStore {
    static let shared = AgentNotesStore()

    static let directoryName = "agent_notes"
    static let fileName = "agent_notes.json"
    static let maxTitleLength = 120
    static let maxBodyLength = 4_000
    static let maxAuthorLength = 48
    nonisolated static let maxDedupKeyLength = 128
    static let maxStoredNotes = 240
    nonisolated static let dedupWindowMs: Int64 = 72 * 3_600_000
    nonisolated static let maxAutoNotesPerDay = 3
    nonisolated static let titleSimilarityThreshold: Double = 0.72
    nonisolated static let maxTrackedCloudIds = 500

    private(set) var state: AgentNotesState = AgentNotesState()
    private(set) var revision: Int = 0

    @ObservationIgnored private let storageFileURL: URL?
    @ObservationIgnored private var storageLoadError: String?
    @ObservationIgnored private let clock: () -> Int64
    @ObservationIgnored private let calendar: Calendar
    @ObservationIgnored private let idGenerator: () -> String

    init(
        storageFileURL: URL? = AgentNotesStore.defaultStorageFileURL(),
        clock: @escaping () -> Int64 = { Int64((Date().timeIntervalSince1970 * 1_000).rounded()) },
        calendar: Calendar = .current,
        idGenerator: @escaping () -> String = { UUID().uuidString.lowercased() }
    ) {
        self.storageFileURL = storageFileURL
        self.clock = clock
        self.calendar = calendar
        self.idGenerator = idGenerator
        do {
            self.state = try Self.loadFromDisk(fileURL: storageFileURL)
        } catch {
            self.storageLoadError = error.localizedDescription
            agentNotesLogger.warning("Could not load persisted agent notes: \(error.localizedDescription, privacy: .public)")
        }
    }

    static func defaultStorageFileURL() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base
            .appendingPathComponent("AmberAgent", isDirectory: true)
            .appendingPathComponent(directoryName, isDirectory: true)
            .appendingPathComponent(fileName, isDirectory: false)
    }

    func listActive() -> [AgentNoteItem] {
        state.notes
            .filter { !$0.archived }
            .sorted { lhs, rhs in
                if lhs.pinned != rhs.pinned { return lhs.pinned && !rhs.pinned }
                return lhs.createdAtMs > rhs.createdAtMs
            }
    }

    func unreadCount() -> Int {
        state.notes.filter { !$0.archived && !$0.read }.count
    }

    func findById(_ id: String?) -> AgentNoteItem? {
        guard let clean = id?.trimmingCharacters(in: .whitespacesAndNewlines), !clean.isEmpty else {
            return nil
        }
        return state.notes.first { $0.id == clean }
    }

    @discardableResult
    func add(
        title: String,
        body: String,
        authorName: String,
        authorBotId: String? = nil,
        authorAvatarEmoji: String? = nil,
        isMainPersona: Bool = true,
        conversationId: String? = nil,
        sourceKind: AgentNoteSourceKind = .botNote,
        pinned: Bool = false,
        id: String? = nil,
        dedupKey: String? = nil,
        category: AgentNoteCategory? = nil,
        isUserRequested: Bool = false
    ) throws -> AgentNoteItem {
        let cleanBody = Self.sanitizeMultiLine(body, maxLength: Self.maxBodyLength)
        let rawCleanTitle = Self.sanitizeSingleLine(title, maxLength: Self.maxTitleLength)
        let cleanTitle = rawCleanTitle.isEmpty ? Self.deriveTitleFromBody(cleanBody) : rawCleanTitle
        guard !cleanTitle.isEmpty, cleanBody.nilIfBlank != nil else {
            throw AgentNotesStoreError.emptyContent
        }
        let cleanAuthor = Self.sanitizeSingleLine(authorName, maxLength: Self.maxAuthorLength).nilIfBlank
            ?? AgentSoulStore.defaultDisplayName
        let cleanEmoji = authorAvatarEmoji?.trimmingCharacters(in: .whitespacesAndNewlines)
            .nilIfBlank
            .map { String($0.prefix(8)) }
        let cleanConvId = conversationId?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfBlank
        let cleanBotId = authorBotId?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfBlank
        let explicitId = id?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfBlank
        let cleanDedupKey = dedupKey.map { Self.sanitizeSingleLine($0, maxLength: Self.maxDedupKeyLength) }?.nilIfBlank

        if let explicitId, let existing = state.notes.first(where: { $0.id == explicitId }) {
            // Idempotent write for retries: never resurrect an archived note or duplicate it.
            return existing
        }

        let wasArchived = explicitId.map(state.archivedNoteIds.contains) ?? false
        let now = clock()
        if wasArchived {
            return AgentNoteItem(
                id: explicitId ?? idGenerator(),
                authorBotId: cleanBotId,
                authorName: cleanAuthor,
                authorAvatarEmoji: cleanEmoji,
                isMainPersona: isMainPersona,
                title: cleanTitle,
                body: cleanBody,
                createdAtMs: now,
                conversationId: cleanConvId,
                pinned: false,
                read: true,
                archived: true,
                sourceKind: sourceKind,
                dedupKey: cleanDedupKey,
                category: category,
                isUserRequested: isUserRequested
            )
        }

        // Guardrail 1: Explicit dedupKey deduplication within 72h rolling window (including archived notes).
        if let cleanDedupKey,
           let existing = state.notes.first(where: { note in
               note.dedupKey == cleanDedupKey
                   && Self.isWithinWindow(createdAtMs: note.createdAtMs, nowMs: now, windowMs: Self.dedupWindowMs)
           }) {
            throw AgentNotesStoreError.duplicateNote(existingId: existing.id, reason: "dedup_key")
        }

        // Guardrail 2: Normalized title & content similarity deduplication within 72h for automated notes.
        if !isUserRequested && explicitId == nil,
           let existing = state.notes.first(where: { note in
               Self.isWithinWindow(createdAtMs: note.createdAtMs, nowMs: now, windowMs: Self.dedupWindowMs)
                   && Self.isNearDuplicateContent(
                       lhsTitle: cleanTitle,
                       lhsBody: cleanBody,
                       rhsTitle: note.title,
                       rhsBody: note.body
                   )
           }) {
            let reason = Self.isSimilarTitle(cleanTitle, existing.title) ? "similar_title" : "similar_content"
            throw AgentNotesStoreError.duplicateNote(existingId: existing.id, reason: reason)
        }

        // Guardrail 3: Daily auto-note quota (<= 3/day, explicit user requests and explicit-ID system writes excluded).
        let countsTowardAutoQuota = explicitId == nil && !isUserRequested && (sourceKind == .botNote || sourceKind == .heartbeat)
        if countsTowardAutoQuota {
            let todayDate = Date(timeIntervalSince1970: Double(now) / 1_000)
            let autoCountToday = state.notes.filter { note in
                !note.isUserRequested
                    && (note.sourceKind == .botNote || note.sourceKind == .heartbeat)
                    && calendar.isDate(Date(timeIntervalSince1970: Double(note.createdAtMs) / 1_000), inSameDayAs: todayDate)
            }.count
            if autoCountToday >= Self.maxAutoNotesPerDay {
                throw AgentNotesStoreError.dailyQuotaExceeded(limit: Self.maxAutoNotesPerDay)
            }
        }

        let item = AgentNoteItem(
            id: explicitId ?? idGenerator(),
            authorBotId: cleanBotId,
            authorName: cleanAuthor,
            authorAvatarEmoji: cleanEmoji,
            isMainPersona: isMainPersona,
            title: cleanTitle,
            body: cleanBody,
            createdAtMs: now,
            conversationId: cleanConvId,
            pinned: pinned,
            read: false,
            archived: false,
            sourceKind: sourceKind,
            dedupKey: cleanDedupKey,
            category: category,
            isUserRequested: isUserRequested
        )
        var next = state
        next.notes = Array(([item] + next.notes).prefix(Self.maxStoredNotes))
        try commit(next)
        return item
    }

    func update(id: String, title: String? = nil, body: String? = nil, read: Bool? = nil,
                pinned: Bool? = nil, archived: Bool? = nil) throws -> AgentNoteItem? {
        guard let index = state.notes.firstIndex(where: { $0.id == id }) else { return nil }
        var next = state
        var note = next.notes[index]
        if let title { note.title = Self.sanitizeSingleLine(title, maxLength: Self.maxTitleLength) }
        if let body {
            note.body = Self.sanitizeMultiLine(body, maxLength: Self.maxBodyLength)
            guard !note.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw AgentNotesStoreError.emptyContent }
        }
        if let read { note.read = read }
        if let pinned { note.pinned = pinned }
        if let archived {
            note.archived = archived
            note.read = true
            if archived { next.archivedNoteIds.insert(id) } else { next.archivedNoteIds.remove(id) }
        }
        next.notes[index] = note
        if next != state { try commit(next) }
        return note
    }

    func clearLocalNotes() throws -> Int {
        var next = state
        let count = next.notes.count
        next.archivedNoteIds.formUnion(next.notes.map(\.id))
        next.notes.removeAll()
        if next != state { try commit(next) }
        return count
    }

    // Local wall state only. Restoring a card never submits new feedback or replays a signal.
    func setCloudState(id: String, pinned: Bool? = nil, archived: Bool? = nil, read: Bool = false) throws {
        var next = state
        if let pinned {
            next.pinnedCloudSignalIds.removeAll { $0 == id }
            if pinned { next.pinnedCloudSignalIds = Self.capOrderedUnique(next.pinnedCloudSignalIds + [id]) }
        }
        if let archived {
            next.archivedCloudSignalIds.removeAll { $0 == id }
            if archived { next.archivedCloudSignalIds.append(id) }
        }
        if read || archived != nil { next.readCloudSignalIds = Self.capOrderedUnique(next.readCloudSignalIds + [id]) }
        if next != state { try commit(next) }
    }

    @discardableResult
    func markRead(_ id: String) -> Bool {
        guard let index = state.notes.firstIndex(where: { $0.id == id }) else { return false }
        guard !state.notes[index].read else { return false }
        var next = state
        next.notes[index].read = true
        try? commit(next)
        return true
    }

    @discardableResult
    func togglePinned(_ id: String) -> Bool {
        guard let index = state.notes.firstIndex(where: { $0.id == id }) else { return false }
        guard !state.notes[index].archived else { return false }
        var next = state
        let nextPinned = !next.notes[index].pinned
        next.notes[index].pinned = nextPinned
        try? commit(next)
        return nextPinned
    }

    @discardableResult
    func archive(_ id: String) -> Bool {
        guard let index = state.notes.firstIndex(where: { $0.id == id }) else { return false }
        guard !state.notes[index].archived else { return false }
        var next = state
        next.notes[index].archived = true
        next.notes[index].read = true
        next.notes[index].pinned = false
        next.archivedNoteIds.insert(id)
        return (try? commit(next)) != nil
    }

    @discardableResult
    func markCloudCardRead(_ signalId: String) -> Bool {
        guard let key = signalId.trimmingCharacters(in: .whitespacesAndNewlines).nilIfBlank else {
            return false
        }
        guard !state.readCloudSignalSet.contains(key) else { return false }
        var next = state
        next.readCloudSignalIds = Self.capOrderedUnique(next.readCloudSignalIds + [key])
        try? commit(next)
        return true
    }

    @discardableResult
    func toggleCloudCardPinned(_ signalId: String) -> Bool {
        guard let key = signalId.trimmingCharacters(in: .whitespacesAndNewlines).nilIfBlank else {
            return false
        }
        guard !state.archivedCloudSignalSet.contains(key) else { return false }
        var next = state
        let nowPinned: Bool
        if let idx = next.pinnedCloudSignalIds.firstIndex(of: key) {
            next.pinnedCloudSignalIds.remove(at: idx)
            nowPinned = false
        } else {
            next.pinnedCloudSignalIds = Self.capOrderedUnique(next.pinnedCloudSignalIds + [key])
            nowPinned = true
        }
        try? commit(next)
        return nowPinned
    }

    @discardableResult
    func archiveCloudCard(_ signalId: String) -> Bool {
        guard let key = signalId.trimmingCharacters(in: .whitespacesAndNewlines).nilIfBlank else {
            return false
        }
        guard !state.archivedCloudSignalSet.contains(key) else { return false }
        var next = state
        next.archivedCloudSignalIds.append(key)
        next.readCloudSignalIds = Self.capOrderedUnique(next.readCloudSignalIds + [key])
        next.pinnedCloudSignalIds.removeAll { $0 == key }
        return (try? commit(next)) != nil
    }

    @discardableResult
    func mergeArchivedCloudSignalIds(_ signalIds: [String]) -> Bool {
        guard !signalIds.isEmpty else { return false }
        var seen = state.archivedCloudSignalSet
        var added: [String] = []
        for raw in signalIds {
            guard let key = raw.trimmingCharacters(in: .whitespacesAndNewlines).nilIfBlank else { continue }
            if seen.insert(key).inserted {
                added.append(key)
            }
        }
        guard !added.isEmpty else { return false }
        let addedSet = Set(added)
        var next = state
        next.archivedCloudSignalIds.append(contentsOf: added)
        next.readCloudSignalIds = Self.capOrderedUnique(next.readCloudSignalIds + added)
        next.pinnedCloudSignalIds.removeAll { addedSet.contains($0) }
        return (try? commit(next)) != nil
    }

    // MARK: - Persistence (Atomic File Write)

    private static func loadFromDisk(fileURL: URL?) throws -> AgentNotesState {
        guard let fileURL else { return AgentNotesState() }
        do {
            let data = try Data(contentsOf: fileURL)
            let envelope = try JSONDecoder().decode(PersistedAgentNotesEnvelope.self, from: data)
            var seenIds = Set<String>()
            let notes = envelope.notes.filter { note in
                let cleanId = note.id.trimmingCharacters(in: .whitespacesAndNewlines)
                let cleanBody = note.body.trimmingCharacters(in: .whitespacesAndNewlines)
                return !cleanId.isEmpty && !cleanBody.isEmpty && seenIds.insert(cleanId).inserted
            }
            return AgentNotesState(
                notes: Array(notes.prefix(maxStoredNotes)),
                archivedNoteIds: Set(envelope.archivedNoteIds ?? []).union(notes.lazy.filter(\.archived).map(\.id)),
                pinnedCloudSignalIds: capOrderedUnique(envelope.pinnedCloudSignalIds),
                readCloudSignalIds: capOrderedUnique(envelope.readCloudSignalIds),
                archivedCloudSignalIds: orderedUniqueUncapped(envelope.archivedCloudSignalIds)
            )
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return AgentNotesState()
        }
    }

    private func commit(_ next: AgentNotesState) throws {
        if let storageLoadError {
            throw AgentNotesStoreError.storageWriteFailed(storageLoadError)
        }
        if let fileURL = storageFileURL {
            do {
                let dir = fileURL.deletingLastPathComponent()
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                let envelope = PersistedAgentNotesEnvelope(
                    version: 1,
                    notes: next.notes,
                    pinnedCloudSignalIds: next.pinnedCloudSignalIds,
                    readCloudSignalIds: next.readCloudSignalIds,
                    archivedCloudSignalIds: next.archivedCloudSignalIds,
                    archivedNoteIds: next.archivedNoteIds.sorted()
                )
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys]
                let data = try encoder.encode(envelope)
                try data.write(to: fileURL, options: .atomic)
            } catch {
                throw AgentNotesStoreError.storageWriteFailed(error.localizedDescription)
            }
        }
        state = next
        revision &+= 1
    }

    // MARK: - Deduplication & Title Similarity

    private nonisolated static func isWithinWindow(createdAtMs: Int64, nowMs: Int64, windowMs: Int64) -> Bool {
        let delta = nowMs - createdAtMs
        return delta >= 0 && delta < windowMs
    }

    nonisolated static func normalizedTitleForDedup(_ raw: String) -> String {
        let stripped = AgentNoteMarkdownFormatter.stripMarkdownSyntax(raw)
            .lowercased()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        var text = stripped
        let boilerplatePrefixes = ["会前准备：", "会前准备:", "会议准备：", "会议准备:", "主动提醒：", "主动提醒:", "提醒：", "提醒:"]
        for prefix in boilerplatePrefixes where text.hasPrefix(prefix) {
            text = String(text.dropFirst(prefix.count))
        }
        let filteredScalars = text.unicodeScalars.filter { scalar in
            CharacterSet.alphanumerics.contains(scalar) || isCJKScalar(scalar)
        }
        return String(String.UnicodeScalarView(filteredScalars))
    }

    nonisolated static func titleSimilarity(_ lhs: String, _ rhs: String) -> Double {
        let a = normalizedTitleForDedup(lhs)
        let b = normalizedTitleForDedup(rhs)
        guard !a.isEmpty, !b.isEmpty else { return 0 }
        if a == b { return 1.0 }
        let shorterLen = min(a.count, b.count)
        if shorterLen >= 4 && (a.contains(b) || b.contains(a)) {
            return 0.90
        }
        let tokensA = similarityTokens(a)
        let tokensB = similarityTokens(b)
        guard !tokensA.isEmpty, !tokensB.isEmpty else { return 0 }
        let intersection = tokensA.intersection(tokensB).count
        return (2.0 * Double(intersection)) / Double(tokensA.count + tokensB.count)
    }

    nonisolated static func isSimilarTitle(_ lhs: String, _ rhs: String) -> Bool {
        titleSimilarity(lhs, rhs) >= titleSimilarityThreshold
    }

    /// Detects paraphrased duplicate insight notes across title + body (shared topic prefix,
    /// salient bigram overlap after stripping conversational filler, or shared day/entity anchors).
    nonisolated static func isNearDuplicateContent(
        lhsTitle: String,
        lhsBody: String,
        rhsTitle: String,
        rhsBody: String
    ) -> Bool {
        if isSimilarTitle(lhsTitle, rhsTitle) {
            return true
        }
        let normTitleA = normalizedTitleForDedup(lhsTitle)
        let normTitleB = normalizedTitleForDedup(rhsTitle)
        let prefixLen = commonPrefixLength(normTitleA, normTitleB)

        let combinedA = stripConversationalFiller("\(lhsTitle) \(lhsBody)")
        let combinedB = stripConversationalFiller("\(rhsTitle) \(rhsBody)")
        let tokensA = similarityTokens(combinedA)
        let tokensB = similarityTokens(combinedB)
        guard !tokensA.isEmpty, !tokensB.isEmpty else { return false }

        let intersection = tokensA.intersection(tokensB).count
        let dice = (2.0 * Double(intersection)) / Double(tokensA.count + tokensB.count)
        let minTokens = min(tokensA.count, tokensB.count)
        let overlap = Double(intersection) / Double(minTokens)

        if prefixLen >= 4 && (dice >= 0.20 || overlap >= 0.26) {
            return true
        }
        if dice >= 0.36 {
            return true
        }
        if minTokens >= 8 && overlap >= 0.44 {
            return true
        }

        // Check shared explicit day anchors (e.g. "13号") combined with shared salient topic bigrams.
        let anchorsA = extractDayAnchors("\(lhsTitle) \(lhsBody)")
        let anchorsB = extractDayAnchors("\(rhsTitle) \(rhsBody)")
        if !anchorsA.isDisjoint(with: anchorsB) && (dice >= 0.22 || overlap >= 0.28) {
            return true
        }
        return false
    }

    private nonisolated static let conversationalFillers: [String] = [
        "宝宝", "今黑儿", "今晚", "明晚", "明早", "今早", "这周", "本周", "周日", "周六",
        "周一", "周二", "周三", "周四", "周五", "可甭忘了", "可别忘了", "别忘了", "甭忘了",
        "还得", "再来一遍", "省着点用", "别硬扛", "甭硬扛", "咧", "啦", "呢", "呀", "吧"
    ]

    private nonisolated static func stripConversationalFiller(_ raw: String) -> String {
        var text = AgentNoteMarkdownFormatter.stripMarkdownSyntax(raw).lowercased()
        for filler in conversationalFillers {
            text = text.replacingOccurrences(of: filler, with: " ")
        }
        return text
    }

    private nonisolated static func commonPrefixLength(_ lhs: String, _ rhs: String) -> Int {
        var count = 0
        for (a, b) in zip(lhs, rhs) {
            if a != b { break }
            count += 1
        }
        return count
    }

    private nonisolated static func extractDayAnchors(_ raw: String) -> Set<String> {
        let pattern = #"(?:\d{1,2}\s*月\s*)?\d{1,2}\s*[日号]"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let nsRange = NSRange(raw.startIndex..<raw.endIndex, in: raw)
        var anchors = Set<String>()
        for match in regex.matches(in: raw, range: nsRange) {
            guard let range = Range(match.range, in: raw) else { continue }
            let normalized = raw[range]
                .replacingOccurrences(of: #"\s+"#, with: "", options: .regularExpression)
                .replacingOccurrences(of: "日", with: "号")
            if !normalized.isEmpty {
                anchors.insert(normalized)
            }
        }
        return anchors
    }

    private nonisolated static func isCJKScalar(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x4E00...0x9FFF, 0x3400...0x4DBF, 0x3040...0x30FF, 0xAC00...0xD7AF:
            return true
        default:
            return false
        }
    }

    private nonisolated static func similarityTokens(_ normalized: String) -> Set<String> {
        var tokens = Set<String>()
        var asciiBuffer = ""
        var cjkBuffer: [Character] = []

        func flushASCII() {
            if asciiBuffer.count >= 2 {
                tokens.insert(asciiBuffer)
            }
            asciiBuffer.removeAll(keepingCapacity: true)
        }

        func flushCJK() {
            if cjkBuffer.count == 1 {
                tokens.insert(String(cjkBuffer[0]))
            } else if cjkBuffer.count >= 2 {
                for idx in 0..<(cjkBuffer.count - 1) {
                    tokens.insert(String([cjkBuffer[idx], cjkBuffer[idx + 1]]))
                }
            }
            cjkBuffer.removeAll(keepingCapacity: true)
        }

        for char in normalized {
            if let scalar = char.unicodeScalars.first, isCJKScalar(scalar) {
                flushASCII()
                cjkBuffer.append(char)
            } else if char.isASCII && (char.isLetter || char.isNumber) {
                flushCJK()
                asciiBuffer.append(char)
            } else {
                flushASCII()
                flushCJK()
            }
        }
        flushASCII()
        flushCJK()
        return tokens
    }

    // MARK: - Sanitization

    nonisolated static func deriveTitleFromBody(_ body: String) -> String {
        let trimSet = CharacterSet(charactersIn: "#-*>• \t")
        let firstLine = body
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: trimSet) }
            .first(where: { !$0.isEmpty }) ?? ""
        return sanitizeSingleLine(firstLine, maxLength: 32)
    }

    nonisolated static func sanitizeSingleLine(_ raw: String, maxLength: Int) -> String {
        let collapsed = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        guard collapsed.count > maxLength else { return collapsed }
        return String(collapsed.prefix(max(1, maxLength - 1))).trimmingCharacters(in: .whitespaces) + "…"
    }

    nonisolated static func sanitizeMultiLine(_ raw: String, maxLength: Int) -> String {
        guard raw.count > maxLength else { return raw }
        return String(raw.prefix(max(1, maxLength - 1))) + "…"
    }

    private nonisolated static func orderedUniqueUncapped(_ values: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for raw in values {
            let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty, seen.insert(clean).inserted else { continue }
            result.append(clean)
        }
        return result
    }

    private nonisolated static func capOrderedUnique(_ values: [String]) -> [String] {
        let result = orderedUniqueUncapped(values)
        if result.count <= maxTrackedCloudIds {
            return result
        }
        return Array(result.suffix(maxTrackedCloudIds))
    }
}
