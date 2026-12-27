import Darwin
import Foundation
import Observation

enum DesktopAgentNoteSourceKind: String, Codable, Equatable, Sendable {
    case cron
    case heartbeat
    case cloudProactive = "cloud_proactive"
    case botNote = "bot_note"
}

struct DesktopAgentNoteItem: Codable, Equatable, Identifiable, Sendable {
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
    var sourceKind: DesktopAgentNoteSourceKind = .botNote
    var pixelHelperKey: String? = nil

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
        sourceKind: DesktopAgentNoteSourceKind = .botNote,
        pixelHelperKey: String? = nil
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
        self.pixelHelperKey = pixelHelperKey
    }
}

/// Cloud proactive card projected onto the macOS "动态" sticky-note wall.
struct DesktopProactiveCard: Codable, Equatable, Identifiable, Sendable {
    var id: String { signalId }
    var signalId: String
    var eventId: String
    var seq: Int64
    var title: String
    var text: String
    var category: String = ""
    var topicKey: String = ""
    var sourceLabel: String = ""
    var checkPrompt: String? = nil
    var conversationId: String? = nil
    var receivedAtMs: Int64 = 0
    var feedbackState: String? = nil
    var read: Bool? = nil
    var pinned: Bool? = nil

    func applying(_ view: DesktopCloudNoteView?) -> Self {
        guard let view else { return self }
        var result = self
        result.title = view.title ?? title
        result.text = view.body ?? text
        result.read = view.read
        result.pinned = view.pinned
        return result
    }

    static func fromDialogueEvent(_ event: DesktopCloudDialogueEvent) -> DesktopProactiveCard? {
        guard event.kind == "proactive_message", !event.isLegacySilentNote,
              let proactive = event.proactive,
              !proactive.signalId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        let body = event.body(hasClip: false).trimmingCharacters(in: .whitespacesAndNewlines)
        let title = (proactive.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty || !title.isEmpty else { return nil }
        return DesktopProactiveCard(
            signalId: proactive.signalId,
            eventId: event.id.isEmpty ? "proactive:\(proactive.signalId)" : event.id,
            seq: event.seq,
            title: title.isEmpty ? "主动发现" : title,
            text: String(body.prefix(DesktopAgentNotesStore.maxBodyLength)),
            category: proactive.category ?? "",
            topicKey: proactive.topicKey ?? "",
            sourceLabel: proactive.sourceLabel ?? "",
            checkPrompt: proactive.checkPrompt,
            conversationId: event.conversationId,
            receivedAtMs: event.effectiveTimestampMs ?? 0,
            feedbackState: nil
        )
    }
}

struct DesktopAgentNotesState: Equatable, Sendable {
    var notes: [DesktopAgentNoteItem] = []
    var retiredArchivedNoteIds: Set<String> = []
    var pinnedCloudSignalIds: Set<String> = []
    var unpinnedCloudSignalIds: Set<String> = []
    var readCloudSignalIds: Set<String> = []
    var archivedCloudSignalIds: Set<String> = []
    func isCloudCardPinned(_ id: String, cloudPinned: Bool) -> Bool {
        pinnedCloudSignalIds.contains(id) || (cloudPinned && !unpinnedCloudSignalIds.contains(id))
    }

    // nil marks a pre-sync store. Only migrate IDs found in that gateway's own projection.
    var pendingDismissals: [String: Set<String>]?
}

private struct PersistedAgentNotesEnvelope: Codable, Sendable {
    var version: Int = 1
    var notes: [DesktopAgentNoteItem] = []
    var retiredArchivedNoteIds: [String]? = nil
    var pinnedCloudSignalIds: [String] = []
    var unpinnedCloudSignalIds: [String]?
    var readCloudSignalIds: [String] = []
    var archivedCloudSignalIds: [String] = []
    var pendingDismissals: [String: Set<String>]?
}

enum DesktopAgentNotesError: LocalizedError, Equatable, Sendable {
    case emptyContent
    case storageFailure(String)

    var errorDescription: String? {
        switch self {
        case .emptyContent:
            "便签标题与内容不能为空"
        case .storageFailure(let detail):
            "无法保存便签数据：\(detail)"
        }
    }
}

/// Atomic JSON file-backed store for the "动态" sticky-note wall.
///
/// Persists agent-authored notes (from `leave_note`, local scheduled tasks, and heartbeat)
/// plus local read / pin / archive overrides for projected Cloud Proactive cards so archived
/// items never resurrect across restarts.
@MainActor @Observable
final class DesktopAgentNotesStore {
    nonisolated static let maxTitleLength = 120
    nonisolated static let maxBodyLength = 4_000
    nonisolated static let maxAuthorLength = 48
    nonisolated static let maxStoredNotes = 240
    private(set) var state: DesktopAgentNotesState

    @ObservationIgnored private let storageFile: URL?
    @ObservationIgnored private let loadFailed: Bool
    @ObservationIgnored private let clockMs: () -> Int64
    @ObservationIgnored private let idGenerator: () -> String

    init(
        storageFile: URL? = nil,
        clockMs: @escaping () -> Int64 = { Int64((Date().timeIntervalSince1970 * 1_000).rounded()) },
        idGenerator: @escaping () -> String = { UUID().uuidString.lowercased() }
    ) {
        self.storageFile = storageFile
        self.clockMs = clockMs
        self.idGenerator = idGenerator
        do {
            self.state = try Self.loadFromDisk(storageFile)
            self.loadFailed = false
        } catch {
            self.state = DesktopAgentNotesState()
            self.loadFailed = true
        }
    }

    func listActive() -> [DesktopAgentNoteItem] {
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

    func findById(_ id: String?) -> DesktopAgentNoteItem? {
        guard let clean = id?.trimmingCharacters(in: .whitespacesAndNewlines), !clean.isEmpty else { return nil }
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
        sourceKind: DesktopAgentNoteSourceKind = .botNote,
        pinned: Bool = false,
        id: String? = nil,
        pixelHelperKey: String? = nil
    ) throws -> DesktopAgentNoteItem {
        let cleanBody = Self.sanitizeMultiLine(body, maxLength: Self.maxBodyLength)
        let rawCleanTitle = Self.sanitizeSingleLine(title, maxLength: Self.maxTitleLength)
        let cleanTitle = rawCleanTitle.isEmpty ? Self.deriveTitleFromBody(cleanBody) : rawCleanTitle
        guard !cleanTitle.isEmpty && !cleanBody.isEmpty else {
            throw DesktopAgentNotesError.emptyContent
        }
        let cleanAuthorRaw = Self.sanitizeSingleLine(authorName, maxLength: Self.maxAuthorLength)
        let cleanAuthor = cleanAuthorRaw.isEmpty ? DesktopAgentSoulStore.defaultDisplayName : cleanAuthorRaw
        let cleanEmoji = authorAvatarEmoji?.trimmingCharacters(in: .whitespacesAndNewlines)
            .nilIfEmptyNote.map { String($0.prefix(8)) }
        let cleanConvId = conversationId?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmptyNote
        let cleanBotId = authorBotId?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmptyNote
        let explicitId = id?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmptyNote

        if let explicitId, let existing = state.notes.first(where: { $0.id == explicitId }) {
            // Idempotent write: never duplicate or resurrect an archived note.
            return existing
        }

        let wasArchived = explicitId.map(state.retiredArchivedNoteIds.contains) ?? false
        let item = DesktopAgentNoteItem(
            id: explicitId ?? idGenerator(),
            authorBotId: cleanBotId,
            authorName: cleanAuthor,
            authorAvatarEmoji: cleanEmoji,
            isMainPersona: isMainPersona,
            title: cleanTitle,
            body: cleanBody,
            createdAtMs: clockMs(),
            conversationId: cleanConvId,
            pinned: pinned && !wasArchived,
            read: wasArchived,
            archived: wasArchived,
            sourceKind: sourceKind,
            pixelHelperKey: pixelHelperKey
        )
        guard !wasArchived else { return item }
        var next = state
        next.notes.insert(item, at: 0)
        if next.notes.count > Self.maxStoredNotes {
            let evicted = next.notes.removeLast()
            if evicted.archived { next.retiredArchivedNoteIds.insert(evicted.id) }
        }
        try commit(next)
        return item
    }

    func update(id: String, title: String? = nil, body: String? = nil, restore: Bool = false) throws {
        guard let index = state.notes.firstIndex(where: { $0.id == id }) else { return }
        var next = state
        if let title { next.notes[index].title = Self.sanitizeSingleLine(title, maxLength: Self.maxTitleLength) }
        if let body { next.notes[index].body = Self.sanitizeMultiLine(body, maxLength: Self.maxBodyLength) }
        guard !next.notes[index].title.isEmpty, !next.notes[index].body.isEmpty else {
            throw DesktopAgentNotesError.emptyContent
        }
        if restore && next.notes[index].archived {
            next.notes[index].archived = false
            next.notes[index].read = true
        }
        if next != state { try commit(next) }
    }

    @discardableResult
    func markRead(id: String) throws -> Bool {
        guard let index = state.notes.firstIndex(where: { $0.id == id }) else { return false }
        guard !state.notes[index].read else { return false }
        var next = state
        next.notes[index].read = true
        try commit(next)
        return true
    }

    @discardableResult
    func togglePinned(id: String) throws -> Bool {
        guard let index = state.notes.firstIndex(where: { $0.id == id }) else { return false }
        guard !state.notes[index].archived else { return false }
        var next = state
        let nextPinned = !next.notes[index].pinned
        next.notes[index].pinned = nextPinned
        try commit(next)
        return nextPinned
    }

    @discardableResult
    func archive(id: String) throws -> Bool {
        guard let index = state.notes.firstIndex(where: { $0.id == id }) else { return false }
        guard !state.notes[index].archived else { return false }
        var next = state
        next.notes[index].archived = true
        next.notes[index].read = true
        next.notes[index].pinned = false
        try commit(next)
        return true
    }

    @discardableResult
    func markCloudCardRead(signalId: String) throws -> Bool {
        guard let key = signalId.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmptyNote else { return false }
        guard !state.readCloudSignalIds.contains(key) else { return false }
        var next = state
        next.readCloudSignalIds.insert(key)
        try commit(next)
        return true
    }

    @discardableResult
    func toggleCloudCardPinned(signalId: String, cloudPinned: Bool = false) throws -> Bool {
        guard let key = signalId.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmptyNote else { return false }
        guard !state.archivedCloudSignalIds.contains(key) else { return false }
        var next = state
        let nowPinned = !state.isCloudCardPinned(key, cloudPinned: cloudPinned)
        next.pinnedCloudSignalIds.remove(key)
        next.unpinnedCloudSignalIds.remove(key)
        // Store an override only when the local choice differs from the cloud projection.
        if nowPinned != cloudPinned {
            if nowPinned { next.pinnedCloudSignalIds.insert(key) }
            else { next.unpinnedCloudSignalIds.insert(key) }
        }
        try commit(next)
        return nowPinned
    }

    @discardableResult
    func archiveCloudCard(signalId: String) throws -> Bool {
        guard let key = signalId.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmptyNote else { return false }
        guard !state.archivedCloudSignalIds.contains(key) else { return false }
        var next = state
        next.archivedCloudSignalIds.insert(key)
        next.readCloudSignalIds.remove(key)
        next.pinnedCloudSignalIds.remove(key)
        next.unpinnedCloudSignalIds.remove(key)
        try commit(next)
        return true
    }

    func migrateDismissals(gateway: String, cards: [DesktopProactiveCard]) throws {
        guard state.pendingDismissals == nil, !state.archivedCloudSignalIds.isEmpty else { return }
        let matched = state.archivedCloudSignalIds.intersection(cards.map(\.signalId))
        guard !matched.isEmpty else { return }
        var next = state
        next.pendingDismissals = [gateway: matched]
        try commit(next)
    }

    /// Commit the visible selection and its pending feedback together. New arrivals stay on the wall.
    func archiveEntries(_ entries: [DesktopNotesWallEntry], gateway: String?, snapshot: Set<String> = []) throws {
        let local = Set(entries.filter { !$0.isCloudCard }.map(\.rawId))
        let cloud = Set(entries.filter(\.isCloudCard).map(\.rawId)).union(snapshot)
        var next = state
        for index in next.notes.indices where local.contains(next.notes[index].id) {
            next.notes[index].archived = true
            next.notes[index].read = true
            next.notes[index].pinned = false
        }
        if let gateway, !cloud.isEmpty {
            if next.pendingDismissals == nil { next.pendingDismissals = [:] }
            next.pendingDismissals?[gateway, default: []].formUnion(cloud)
        }
        next.archivedCloudSignalIds.formUnion(cloud)
        next.readCloudSignalIds.subtract(cloud)
        next.pinnedCloudSignalIds.subtract(cloud)
        next.unpinnedCloudSignalIds.subtract(cloud)
        try commit(next)
    }

    func restoreCloudNotes(_ ids: Set<String>, gateway: String) throws {
        let restored = ids.subtracting(state.pendingDismissals?[gateway] ?? [])
            .intersection(state.archivedCloudSignalIds)
        guard !restored.isEmpty else { return }
        var next = state
        next.archivedCloudSignalIds.subtract(restored)
        next.readCloudSignalIds.formUnion(restored)
        try commit(next)
    }

    func acknowledgeDismissals(_ ids: Set<String>, gateway: String) throws {
        guard !ids.isEmpty else { return }
        var next = state
        next.pendingDismissals?[gateway]?.subtract(ids)
        try commit(next)
    }

    // MARK: - Persistence

    private func commit(_ next: DesktopAgentNotesState) throws {
        guard !loadFailed else {
            throw DesktopAgentNotesError.storageFailure("原有便签数据无法读取，请先检查数据文件。")
        }
        if let storageFile {
            let envelope = PersistedAgentNotesEnvelope(
                version: 1,
                notes: next.notes,
                retiredArchivedNoteIds: next.retiredArchivedNoteIds.sorted(),
                pinnedCloudSignalIds: next.pinnedCloudSignalIds.sorted(),
                unpinnedCloudSignalIds: next.unpinnedCloudSignalIds.sorted(),
                readCloudSignalIds: next.readCloudSignalIds.sorted(),
                archivedCloudSignalIds: next.archivedCloudSignalIds.sorted(),
                pendingDismissals: next.pendingDismissals
            )
            do {
                try Self.writeAtomically(envelope, to: storageFile)
            } catch {
                throw DesktopAgentNotesError.storageFailure(error.localizedDescription)
            }
        }
        state = next
    }

    private nonisolated static func loadFromDisk(_ file: URL?) throws -> DesktopAgentNotesState {
        guard let file else { return DesktopAgentNotesState() }
        do {
            let data = try Data(contentsOf: file)
            let envelope = try JSONDecoder().decode(PersistedAgentNotesEnvelope.self, from: data)
            guard envelope.version == 1 else { throw CocoaError(.fileReadCorruptFile) }
            var seen = Set<String>()
            let notes = envelope.notes.filter { note in
                let cleanId = note.id.trimmingCharacters(in: .whitespacesAndNewlines)
                let cleanBody = note.body.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !cleanId.isEmpty, !cleanBody.isEmpty else { return false }
                return seen.insert(cleanId).inserted
            }
            return DesktopAgentNotesState(
                notes: Array(notes.prefix(maxStoredNotes)),
                retiredArchivedNoteIds: Set(envelope.retiredArchivedNoteIds ?? [])
                    .union(notes.dropFirst(maxStoredNotes).filter(\.archived).map(\.id)),
                pinnedCloudSignalIds: Set(envelope.pinnedCloudSignalIds.compactMap(\.nilIfBlankNote)),
                unpinnedCloudSignalIds: Set(envelope.unpinnedCloudSignalIds ?? []),
                readCloudSignalIds: Set(envelope.readCloudSignalIds.compactMap(\.nilIfBlankNote)),
                archivedCloudSignalIds: Set(envelope.archivedCloudSignalIds.compactMap(\.nilIfBlankNote)),
                pendingDismissals: envelope.pendingDismissals
            )
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return DesktopAgentNotesState()
        }
    }

    private nonisolated static func writeAtomically(_ envelope: PersistedAgentNotesEnvelope, to file: URL) throws {
        let directory = file.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let payload = try encoder.encode(envelope)
        let tempURL = directory.appendingPathComponent(".agent-notes-\(UUID().uuidString.lowercased()).tmp")
        defer { try? FileManager.default.removeItem(at: tempURL) }

        FileManager.default.createFile(atPath: tempURL.path, contents: nil)
        let handle = try FileHandle(forWritingTo: tempURL)
        do {
            try handle.write(contentsOf: payload)
            if fsync(handle.fileDescriptor) != 0 {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            try handle.close()
        } catch {
            try? handle.close()
            throw error
        }
        if FileManager.default.fileExists(atPath: file.path) {
            _ = try FileManager.default.replaceItemAt(file, withItemAt: tempURL)
        } else {
            try FileManager.default.moveItem(at: tempURL, to: file)
        }
    }

    // MARK: - Helpers

    nonisolated static func deriveTitleFromBody(_ body: String) -> String {
        let firstLine = body
            .replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n")
            .lazy.map { DesktopNoteMarkdownPreview.stripSyntax(String($0)) }
            .first { !$0.isEmpty } ?? ""
        return sanitizeSingleLine(firstLine, maxLength: 32)
    }

    nonisolated static func sanitizeSingleLine(_ raw: String, maxLength: Int) -> String {
        let collapsed = raw.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard collapsed.count > maxLength else { return collapsed }
        return String(collapsed.prefix(max(1, maxLength - 1))).trimmingCharacters(in: .whitespaces) + "…"
    }

    nonisolated static func sanitizeMultiLine(_ raw: String, maxLength: Int) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > maxLength else { return trimmed }
        return String(trimmed.prefix(max(1, maxLength - 1))).trimmingCharacters(in: .whitespacesAndNewlines) + "…"
    }
}

// MARK: - Notes Wall Projection

struct DesktopNotesWallEntry: Equatable, Identifiable, Sendable {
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
    let conversationId: UUID?
    let pinned: Bool
    let read: Bool
    let sourceKind: DesktopAgentNoteSourceKind
    let cloudCard: DesktopProactiveCard?

    var pixelHelperKey: String? = nil
}

struct DesktopNotesWallProjection: Equatable, Sendable {
    let focusNote: DesktopNotesWallEntry?
    let gridNotes: [DesktopNotesWallEntry]
    let unreadCount: Int

    var entries: [DesktopNotesWallEntry] { [focusNote].compactMap { $0 } + gridNotes }

    var isEmpty: Bool {
        focusNote == nil && gridNotes.isEmpty
    }

    func findById(_ id: String?) -> DesktopNotesWallEntry? {
        guard let id else { return nil }
        if focusNote?.id == id { return focusNote }
        return gridNotes.first { $0.id == id }
    }
}

enum DesktopNotesWallBuilder {
    static let defaultMainPersonaName = "Amber"

    static func unreadCount(notesState: DesktopAgentNotesState, cloudCards: [DesktopProactiveCard]) -> Int {
        notesState.notes.count {
            !$0.archived && !$0.read && (!$0.body.trimmingCharacters(in: .newlines).isEmpty
                || !DesktopNoteMarkdownPreview.stripSyntax(sanitizeNoteTitle($0.title)).isEmpty)
        } + cloudCards.count {
            $0.feedbackState == nil && $0.read != true && !notesState.archivedCloudSignalIds.contains($0.signalId)
                && !notesState.readCloudSignalIds.contains($0.signalId)
        }
    }

    static func sanitizeNoteTitle(_ raw: String) -> String {
        let noUUID = raw.replacingOccurrences(
            of: #"[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}"#,
            with: "",
            options: .regularExpression
        )
        return noUUID
            .replacingOccurrences(of: #"[ \t]{2,}"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func build(
        notesState: DesktopAgentNotesState,
        cloudCards: [DesktopProactiveCard] = [],
        mainConversationId: UUID? = nil,
        mainPersonaName: String = DesktopNotesWallBuilder.defaultMainPersonaName,
        specialistBots: [DesktopSpecialistBot] = []
    ) -> DesktopNotesWallProjection {
        let trimmedMain = mainPersonaName.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedMainName = trimmedMain.isEmpty ? DesktopNotesWallBuilder.defaultMainPersonaName : trimmedMain
        let botsById = Dictionary(uniqueKeysWithValues: specialistBots.map { ($0.id, $0) })
        var allEntries: [DesktopNotesWallEntry] = []

        // 1. On-device persisted notes (leave_note / local scheduled tasks / heartbeat).
        for note in notesState.notes where !note.archived {
            let cleanBody = note.body.trimmingCharacters(in: .newlines)
            let strippedTitle = DesktopNoteMarkdownPreview.stripSyntax(sanitizeNoteTitle(note.title))
            let firstBodyLine = cleanBody.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? ""
            let cleanTitle = strippedTitle.isEmpty ? DesktopNoteMarkdownPreview.stripSyntax(firstBodyLine) : strippedTitle
            if cleanTitle.isEmpty && cleanBody.isEmpty { continue }

            let liveBot = note.authorBotId.flatMap { botsById[$0] }
            let authorName: String
            if let liveBot {
                authorName = liveBot.name
            } else if note.isMainPersona {
                authorName = resolvedMainName
            } else {
                let candidate = note.authorName.trimmingCharacters(in: .whitespacesAndNewlines)
                authorName = candidate.isEmpty ? resolvedMainName : candidate
            }

            let authorEmoji: String?
            if let liveBot {
                authorEmoji = liveBot.avatarEmoji
            } else if !note.isMainPersona {
                authorEmoji = note.authorAvatarEmoji?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmptyNote
                    ?? DesktopSpecialistBotStore.defaultAvatarEmoji
            } else {
                authorEmoji = nil
            }

            let convID = note.conversationId.flatMap(UUID.init(uuidString:))
                ?? liveBot?.conversationID
                ?? mainConversationId

            allEntries.append(DesktopNotesWallEntry(
                id: "note:\(note.id)",
                rawId: note.id,
                isCloudCard: false,
                authorBotId: liveBot?.id ?? note.authorBotId,
                authorName: authorName,
                authorAvatarEmoji: authorEmoji,
                isMainPersona: note.isMainPersona && liveBot == nil,
                title: cleanTitle,
                body: cleanBody,
                createdAtMs: note.createdAtMs,
                conversationId: convID,
                pinned: note.pinned,
                read: note.read,
                sourceKind: note.sourceKind,
                cloudCard: nil,
                pixelHelperKey: note.pixelHelperKey
            ))
        }

        // 2. Cloud Proactive cards projected directly onto the wall.
        for card in cloudCards {
            let feedback = card.feedbackState?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if feedback == "dismiss" || feedback == "mute_topic" { continue }
            if notesState.archivedCloudSignalIds.contains(card.signalId) { continue }

            let cleanBody = card.text.trimmingCharacters(in: .newlines)
            let strippedTitle = DesktopNoteMarkdownPreview.stripSyntax(sanitizeNoteTitle(card.title))
            let cleanTitle = strippedTitle.isEmpty ? "主动发现" : strippedTitle
            if cleanTitle.isEmpty && cleanBody.isEmpty { continue }

            let isRead = feedback != nil || card.read == true || notesState.readCloudSignalIds.contains(card.signalId)
            let isPinned = notesState.isCloudCardPinned(card.signalId, cloudPinned: card.pinned == true)
            let convID = card.conversationId.flatMap(UUID.init(uuidString:)) ?? mainConversationId
            let topic = card.topicKey.trimmingCharacters(in: .whitespacesAndNewlines)

            allEntries.append(DesktopNotesWallEntry(
                id: "cloud:\(card.signalId)",
                rawId: card.signalId,
                isCloudCard: true,
                authorBotId: nil,
                authorName: resolvedMainName,
                authorAvatarEmoji: nil,
                isMainPersona: true,
                title: cleanTitle,
                body: cleanBody,
                createdAtMs: card.receivedAtMs,
                conversationId: convID,
                pinned: isPinned,
                read: isRead,
                sourceKind: .cloudProactive,
                cloudCard: card,
                pixelHelperKey: "cloud:" + (topic.isEmpty ? card.signalId : topic)
            ))
        }

        let sorted = allEntries.sorted { lhs, rhs in
            if lhs.pinned != rhs.pinned { return lhs.pinned && !rhs.pinned }
            if lhs.createdAtMs != rhs.createdAtMs { return lhs.createdAtMs > rhs.createdAtMs }
            return lhs.id < rhs.id
        }
        let focusIndex = sorted.firstIndex { $0.pinned || !$0.read }
        let focusNote = focusIndex.map { sorted[$0] }
        let gridNotes: [DesktopNotesWallEntry]
        if let focusIndex {
            gridNotes = sorted.enumerated().compactMap { $0.offset == focusIndex ? nil : $0.element }
        } else {
            gridNotes = sorted
        }
        return DesktopNotesWallProjection(
            focusNote: focusNote,
            gridNotes: gridNotes,
            unreadCount: sorted.filter { !$0.read }.count
        )
    }
}

private extension String {
    var nilIfEmptyNote: String? { isEmpty ? nil : self }
    var nilIfBlankNote: String? {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
