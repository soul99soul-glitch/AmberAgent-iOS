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
        sourceKind: AgentNoteSourceKind = .botNote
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
    }

    private enum CodingKeys: String, CodingKey {
        case id, authorBotId, authorName, authorAvatarEmoji, isMainPersona
        case title, body, createdAtMs, conversationId, pinned, read, archived, sourceKind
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
    case storageWriteFailed(String)

    var errorDescription: String? {
        switch self {
        case .emptyContent:
            return "便签标题与内容不能为空"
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
    static let maxStoredNotes = 240
    nonisolated static let maxTrackedCloudIds = 500

    private(set) var state: AgentNotesState = AgentNotesState()
    private(set) var revision: Int = 0

    @ObservationIgnored private let storageFileURL: URL?
    @ObservationIgnored private var storageLoadError: String?
    @ObservationIgnored private let clock: () -> Int64
    @ObservationIgnored private let idGenerator: () -> String

    init(
        storageFileURL: URL? = AgentNotesStore.defaultStorageFileURL(),
        clock: @escaping () -> Int64 = { Int64((Date().timeIntervalSince1970 * 1_000).rounded()) },
        idGenerator: @escaping () -> String = { UUID().uuidString.lowercased() }
    ) {
        self.storageFileURL = storageFileURL
        self.clock = clock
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
        id: String? = nil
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

        if let explicitId, let existing = state.notes.first(where: { $0.id == explicitId }) {
            // Idempotent write for retries: never resurrect an archived note or duplicate it.
            return existing
        }

        let wasArchived = explicitId.map(state.archivedNoteIds.contains) ?? false
        let item = AgentNoteItem(
            id: explicitId ?? idGenerator(),
            authorBotId: cleanBotId,
            authorName: cleanAuthor,
            authorAvatarEmoji: cleanEmoji,
            isMainPersona: isMainPersona,
            title: cleanTitle,
            body: cleanBody,
            createdAtMs: clock(),
            conversationId: cleanConvId,
            pinned: pinned && !wasArchived,
            read: wasArchived,
            archived: wasArchived,
            sourceKind: sourceKind
        )
        if wasArchived { return item }
        var next = state
        next.notes = Array(([item] + next.notes).prefix(Self.maxStoredNotes))
        try commit(next)
        return item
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
