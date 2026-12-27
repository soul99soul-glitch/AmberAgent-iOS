import Darwin
import Foundation
import Observation

/// Semantic bucket for an item persisted in `DesktopPersonalTodoStore`:
/// - `todo`: actionable task delegated to or tracked with Amber
/// - `suggested`: overlooked follow-up or proactive idea surfaced by Amber ("为你发现")
/// - `done`: completed milestone recorded directly for recap ("最近做过")
enum DesktopPersonalTodoKind: String, Codable, Equatable, Sendable, CaseIterable {
    case todo
    case suggested
    case done

    var wireValue: String { rawValue }

    static func parse(_ raw: String?) -> DesktopPersonalTodoKind? {
        guard let normalized = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !normalized.isEmpty else { return nil }
        switch normalized {
        case "todo", "task", "active":
            return .todo
        case "suggested", "suggestion", "idea", "discovered":
            return .suggested
        case "done", "completed", "recap":
            return .done
        default:
            return nil
        }
    }
}

struct DesktopPersonalTodoItem: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var title: String
    var note: String = ""
    var kind: DesktopPersonalTodoKind = .todo
    var completed: Bool = false
    var archived: Bool = false
    var pinned: Bool = false
    var resultSummary: String = ""
    var createdAtMs: Int64 = 0
    var updatedAtMs: Int64 = 0
    var completedAtMs: Int64? = nil
    var conversationId: String? = nil
    var sourceLabel: String? = nil

    var isDoneBucket: Bool {
        completed || kind == .done
    }

    init(
        id: String,
        title: String,
        note: String = "",
        kind: DesktopPersonalTodoKind = .todo,
        completed: Bool = false,
        archived: Bool = false,
        pinned: Bool = false,
        resultSummary: String = "",
        createdAtMs: Int64 = 0,
        updatedAtMs: Int64 = 0,
        completedAtMs: Int64? = nil,
        conversationId: String? = nil,
        sourceLabel: String? = nil
    ) {
        self.id = id
        self.title = title
        self.note = note
        self.kind = kind
        self.completed = completed
        self.archived = archived
        self.pinned = pinned
        self.resultSummary = resultSummary
        self.createdAtMs = createdAtMs
        self.updatedAtMs = updatedAtMs
        self.completedAtMs = completedAtMs
        self.conversationId = conversationId
        self.sourceLabel = sourceLabel
    }

    private enum CodingKeys: String, CodingKey {
        case id, title, note, kind, completed, archived, pinned, resultSummary
        case createdAtMs, updatedAtMs, completedAtMs, conversationId, sourceLabel
    }

    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        title = try c.decode(String.self, forKey: .title)
        note = try c.decodeIfPresent(String.self, forKey: .note) ?? ""
        kind = try c.decodeIfPresent(DesktopPersonalTodoKind.self, forKey: .kind) ?? .todo
        completed = try c.decodeIfPresent(Bool.self, forKey: .completed) ?? false
        archived = try c.decodeIfPresent(Bool.self, forKey: .archived) ?? false
        pinned = try c.decodeIfPresent(Bool.self, forKey: .pinned) ?? false
        resultSummary = try c.decodeIfPresent(String.self, forKey: .resultSummary) ?? ""
        createdAtMs = try c.decodeIfPresent(Int64.self, forKey: .createdAtMs) ?? 0
        updatedAtMs = try c.decodeIfPresent(Int64.self, forKey: .updatedAtMs) ?? 0
        completedAtMs = try c.decodeIfPresent(Int64.self, forKey: .completedAtMs)
        conversationId = try c.decodeIfPresent(String.self, forKey: .conversationId)
        sourceLabel = try c.decodeIfPresent(String.self, forKey: .sourceLabel)
    }
}

struct DesktopPersonalTodoState: Equatable, Sendable {
    var items: [DesktopPersonalTodoItem] = []
    var pinnedExternalIds: Set<String> = []
    var completedExternalIds: Set<String> = []
    var dismissedExternalIds: Set<String> = []
    var deletedTimestamps: [String: Int64] = [:]
}

private struct PersistedPersonalTodoEnvelope: Codable, Sendable {
    var version: Int = 1
    var items: [DesktopPersonalTodoItem] = []
    var pinnedExternalIds: [String] = []
    var completedExternalIds: [String] = []
    var dismissedExternalIds: [String] = []
    var deletedTimestamps: [String: Int64]? = nil
}

enum DesktopPersonalTodoError: LocalizedError, Equatable, Sendable {
    case emptyTitle
    case storageFailure(String)

    var errorDescription: String? {
        switch self {
        case .emptyTitle:
            "待办标题不能为空"
        case .storageFailure(let detail):
            "无法保存待办数据：\(detail)"
        }
    }
}

/// Atomic JSON file-backed store for user/agent to-dos, proactive suggestions, completed recap items,
/// and persistent user overrides (pin / complete / dismiss) on aggregated external tasks.
@MainActor @Observable
final class DesktopPersonalTodoStore {
    nonisolated static let maxTitleLength = 140
    nonisolated static let maxNoteLength = 600
    nonisolated static let maxSummaryLength = 240
    nonisolated static let maxSourceLabelLength = 48
    nonisolated static let maxStoredItems = 300
    nonisolated static let maxTrackedExternalIds = 500

    private(set) var state: DesktopPersonalTodoState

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
            self.state = DesktopPersonalTodoState()
            self.loadFailed = true
        }
    }

    func list() -> [DesktopPersonalTodoItem] {
        state.items.filter { !$0.archived }
    }

    func findById(_ id: String?) -> DesktopPersonalTodoItem? {
        guard let clean = id?.trimmingCharacters(in: .whitespacesAndNewlines), !clean.isEmpty else { return nil }
        return state.items.first { $0.id == clean }
    }

    @discardableResult
    func add(
        title: String,
        note: String = "",
        kind: DesktopPersonalTodoKind = .todo,
        resultSummary: String = "",
        pinned: Bool = false,
        conversationId: String? = nil,
        sourceLabel: String? = nil
    ) throws -> DesktopPersonalTodoItem {
        let cleanTitle = Self.sanitizeSingleLine(title, maxLength: Self.maxTitleLength)
        guard !cleanTitle.isEmpty else { throw DesktopPersonalTodoError.emptyTitle }
        let cleanNote = Self.sanitizeMultiLine(note, maxLength: Self.maxNoteLength)
        let cleanSummary = Self.sanitizeSingleLine(resultSummary, maxLength: Self.maxSummaryLength)
        let cleanConvId = conversationId?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmptyTodo
        let cleanSource = sourceLabel?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmptyTodo
            .map { String($0.prefix(Self.maxSourceLabelLength)) }
        let now = clockMs()
        let isDone = kind == .done
        let item = DesktopPersonalTodoItem(
            id: idGenerator(),
            title: cleanTitle,
            note: cleanNote,
            kind: kind,
            completed: isDone,
            pinned: pinned,
            resultSummary: cleanSummary,
            createdAtMs: now,
            updatedAtMs: now,
            completedAtMs: isDone ? now : nil,
            conversationId: cleanConvId,
            sourceLabel: cleanSource
        )
        var next = state
        next.items = Array(([item] + state.items).prefix(Self.maxStoredItems))
        try commit(next)
        return item
    }

    @discardableResult
    func setCompleted(
        id: String,
        completed: Bool,
        resultSummary: String? = nil
    ) throws -> DesktopPersonalTodoItem? {
        guard let index = state.items.firstIndex(where: { $0.id == id }) else { return nil }
        let existing = state.items[index]
        let now = modificationTime(after: existing, now: clockMs())
        let resolvedSummary = resultSummary
            .map { Self.sanitizeSingleLine($0, maxLength: Self.maxSummaryLength) }
            .flatMap(\.nilIfEmptyTodo) ?? existing.resultSummary
        let resolvedKind: DesktopPersonalTodoKind = (!completed && existing.kind == .done) ? .todo : existing.kind
        var updated = existing
        updated.kind = resolvedKind
        updated.completed = completed
        updated.resultSummary = resolvedSummary
        updated.updatedAtMs = now
        updated.completedAtMs = completed ? now : nil
        var next = state
        next.items[index] = updated
        try commit(next)
        return updated
    }

    @discardableResult
    func toggleCompleted(id: String) throws -> DesktopPersonalTodoItem? {
        guard let existing = state.items.first(where: { $0.id == id }) else { return nil }
        return try setCompleted(id: id, completed: !existing.isDoneBucket)
    }

    @discardableResult
    func completeByQuery(
        id: String? = nil,
        title: String? = nil,
        completed: Bool = true,
        resultSummary: String? = nil
    ) throws -> DesktopPersonalTodoItem? {
        let items = list()
        let cleanId = id?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmptyTodo
        let cleanTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmptyTodo
        let target: DesktopPersonalTodoItem?
        if let cleanId {
            target = items.first { $0.id == cleanId }
        } else if let cleanTitle {
            target = items.first { $0.title.caseInsensitiveCompare(cleanTitle) == .orderedSame && $0.isDoneBucket != completed }
                ?? items.first { $0.title.caseInsensitiveCompare(cleanTitle) == .orderedSame }
                ?? items.first { $0.title.localizedCaseInsensitiveContains(cleanTitle) && $0.isDoneBucket != completed }
                ?? items.first { $0.title.localizedCaseInsensitiveContains(cleanTitle) }
        } else {
            return nil
        }
        guard let target else { return nil }
        return try setCompleted(id: target.id, completed: completed, resultSummary: resultSummary)
    }

    func update(id: String, title: String? = nil, note: String? = nil, archived: Bool? = nil,
                reopen: Bool = false) throws -> DesktopPersonalTodoItem? {
        guard let index = state.items.firstIndex(where: { $0.id == id }) else { return nil }
        let existing = state.items[index]
        var item = existing
        if let title {
            item.title = Self.sanitizeSingleLine(title, maxLength: Self.maxTitleLength)
            guard !item.title.isEmpty else { throw DesktopPersonalTodoError.emptyTitle }
        }
        if let note { item.note = Self.sanitizeMultiLine(note, maxLength: Self.maxNoteLength) }
        if let archived { item.archived = archived }
        if reopen {
            item.archived = false
            item.completed = false
            item.completedAtMs = nil
            if item.kind == .done { item.kind = .todo }
        }
        guard item != existing else { return existing }
        item.updatedAtMs = modificationTime(after: existing, now: clockMs())
        var next = state
        next.items[index] = item
        try commit(next)
        return item
    }

    @discardableResult
    func togglePinned(id: String) throws -> DesktopPersonalTodoItem? {
        guard let index = state.items.firstIndex(where: { $0.id == id }) else { return nil }
        var updated = state.items[index]
        updated.pinned.toggle()
        updated.updatedAtMs = modificationTime(after: updated, now: clockMs())
        var next = state
        next.items[index] = updated
        try commit(next)
        return updated
    }

    @discardableResult
    func adoptAndAttachConversation(
        id: String,
        conversationId: String,
        sourceLabel: String? = nil
    ) throws -> DesktopPersonalTodoItem? {
        guard let index = state.items.firstIndex(where: { $0.id == id }),
              state.items[index].kind == .suggested, !state.items[index].completed, !state.items[index].archived,
              let cleanConvId = conversationId.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmptyTodo else {
            return nil
        }
        let cleanSource = sourceLabel?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmptyTodo
            .map { String($0.prefix(Self.maxSourceLabelLength)) }
        var updated = state.items[index]
        updated.kind = .todo
        updated.completed = false
        updated.completedAtMs = nil
        updated.conversationId = cleanConvId
        if let cleanSource { updated.sourceLabel = cleanSource }
        updated.updatedAtMs = modificationTime(after: updated, now: clockMs())
        var next = state
        next.items[index] = updated
        try commit(next)
        return updated
    }

    @discardableResult
    func delete(id: String) throws -> DesktopPersonalTodoItem? {
        guard let existing = state.items.first(where: { $0.id == id }) else { return nil }
        var next = state
        next.items.removeAll { $0.id == id }
        next.deletedTimestamps[id] = modificationTime(after: existing, now: clockMs())
        if next.deletedTimestamps.count > Self.maxTrackedExternalIds {
            let trimmed = next.deletedTimestamps.sorted { $0.value > $1.value }.prefix(Self.maxTrackedExternalIds)
            next.deletedTimestamps = Dictionary(uniqueKeysWithValues: trimmed.map { ($0.key, $0.value) })
        }
        try commit(next)
        return existing
    }

    private func modificationTime(after item: DesktopPersonalTodoItem, now: Int64) -> Int64 {
        let previous = max(item.updatedAtMs, item.createdAtMs)
        return max(now, previous == Int64.max ? previous : previous + 1)
    }

    func exportSyncItems(deviceId: String) -> [DesktopSyncTodoItem] {
        var result: [DesktopSyncTodoItem] = state.items.compactMap { item in
            // Cloud only has open/done/archived. An unaccepted idea must not become
            // an active task on the user's other devices.
            guard item.kind != .suggested else { return nil }
            return DesktopSyncTodoItem(
                id: item.id,
                title: item.title,
                notes: item.note.isEmpty ? nil : item.note,
                status: item.archived ? "archived" : item.isDoneBucket ? "done" : "open",
                dueAtMs: nil,
                priority: item.pinned ? 1 : nil,
                sourceDeviceId: deviceId,
                updatedAtMs: item.updatedAtMs > 0 ? item.updatedAtMs : item.createdAtMs,
                deletedAtMs: nil
            )
        }
        let activeIds = Set(state.items.map(\.id))
        for (deletedId, deletedAtMs) in state.deletedTimestamps where !activeIds.contains(deletedId) {
            result.append(
                DesktopSyncTodoItem(
                    id: deletedId,
                    title: "",
                    notes: nil,
                    status: "archived",
                    dueAtMs: nil,
                    priority: nil,
                    sourceDeviceId: deviceId,
                    updatedAtMs: deletedAtMs,
                    deletedAtMs: deletedAtMs
                )
            )
        }
        return result
    }

    func mergeSyncedItems(_ remoteItems: [DesktopSyncTodoItem]) throws {
        guard !remoteItems.isEmpty else { return }
        var next = state
        var byId = Dictionary(uniqueKeysWithValues: next.items.map { ($0.id, $0) })
        var changed = false

        for remote in remoteItems {
            let cleanId = remote.id.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleanId.isEmpty else { continue }
            let remoteModified = max(remote.updatedAtMs, remote.deletedAtMs ?? 0)
            let localItem = byId[cleanId]
            let localDeletedAt = next.deletedTimestamps[cleanId]
            let localModified = max(localItem.map { max($0.updatedAtMs, $0.createdAtMs) } ?? 0, localDeletedAt ?? 0)

            if remote.deletedAtMs != nil {
                if remoteModified >= localModified {
                    if byId.removeValue(forKey: cleanId) != nil || localDeletedAt != remoteModified {
                        next.deletedTimestamps[cleanId] = remoteModified
                        changed = true
                    }
                }
                continue
            }

            if remoteModified > localModified || (remoteModified == localModified && localDeletedAt == nil) {
                let cleanTitle = Self.sanitizeSingleLine(remote.title, maxLength: Self.maxTitleLength)
                guard !cleanTitle.isEmpty else { continue }
                guard ["open", "done", "archived"].contains(remote.status) else { continue }
                let archived = remote.status == "archived"
                // The wire has one status. Preserve a known prior completion, never infer it from archive.
                let isDone = remote.status == "done" || (archived && localItem?.isDoneBucket == true)
                let updatedItem = DesktopPersonalTodoItem(
                    id: cleanId,
                    title: cleanTitle,
                    note: Self.sanitizeMultiLine(remote.notes ?? "", maxLength: Self.maxNoteLength),
                    kind: localItem.map { !isDone && $0.kind == .done ? .todo : $0.kind } ?? (isDone ? .done : .todo),
                    completed: isDone,
                    archived: archived,
                    pinned: (remote.priority ?? 0) > 0,
                    resultSummary: localItem?.resultSummary ?? "",
                    createdAtMs: localItem?.createdAtMs ?? remote.updatedAtMs,
                    updatedAtMs: remote.updatedAtMs,
                    completedAtMs: isDone ? (localItem?.completedAtMs ?? remote.updatedAtMs) : nil,
                    conversationId: localItem?.conversationId,
                    sourceLabel: localItem?.sourceLabel
                )
                guard updatedItem != localItem else { continue }
                byId[cleanId] = updatedItem
                next.deletedTimestamps.removeValue(forKey: cleanId)
                changed = true
            }
        }

        guard changed else { return }
        next.items = Array(byId.values.sorted { $0.updatedAtMs > $1.updatedAtMs }.prefix(Self.maxStoredItems))
        if next.deletedTimestamps.count > Self.maxTrackedExternalIds {
            let recent = next.deletedTimestamps.sorted { $0.value > $1.value }.prefix(Self.maxTrackedExternalIds)
            next.deletedTimestamps = Dictionary(uniqueKeysWithValues: recent.map { ($0.key, $0.value) })
        }
        try commit(next)
    }

    @discardableResult
    func toggleExternalPinned(_ externalId: String) throws -> Bool {
        guard let key = externalId.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmptyTodo else { return false }
        var next = state
        let nowPinned: Bool
        if next.pinnedExternalIds.contains(key) {
            next.pinnedExternalIds.remove(key)
            nowPinned = false
        } else {
            next.pinnedExternalIds = Self.capSet(next.pinnedExternalIds.union([key]))
            nowPinned = true
        }
        try commit(next)
        return nowPinned
    }

    @discardableResult
    func setExternalCompleted(_ externalId: String, completed: Bool) throws -> Bool {
        guard let key = externalId.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmptyTodo else { return false }
        var next = state
        let changed: Bool
        if completed {
            changed = next.completedExternalIds.insert(key).inserted
            if changed { next.completedExternalIds = Self.capSet(next.completedExternalIds) }
        } else {
            changed = next.completedExternalIds.remove(key) != nil
        }
        if changed { try commit(next) }
        return completed
    }

    @discardableResult
    func toggleExternalCompleted(_ externalId: String) throws -> Bool {
        guard let key = externalId.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmptyTodo else { return false }
        let currentlyCompleted = state.completedExternalIds.contains(key)
        return try setExternalCompleted(key, completed: !currentlyCompleted)
    }

    @discardableResult
    func dismissExternal(_ externalId: String) throws -> Bool {
        guard let key = externalId.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmptyTodo else { return false }
        guard !state.dismissedExternalIds.contains(key) else { return false }
        var next = state
        next.dismissedExternalIds = Self.capSet(next.dismissedExternalIds.union([key]))
        next.pinnedExternalIds.remove(key)
        next.completedExternalIds.remove(key)
        try commit(next)
        return true
    }

    @discardableResult
    func clearCompleted(completedExternalIdsToDismiss: Set<String> = [], personalIDs: Set<String>? = nil) throws -> Int {
        func selected(_ item: DesktopPersonalTodoItem) -> Bool {
            !item.archived && item.isDoneBucket && (personalIDs?.contains(item.id) ?? true)
        }
        let remainingItems = state.items.filter { !selected($0) }
        let removedPersonalCount = state.items.count - remainingItems.count
        let toDismiss: Set<String> = personalIDs != nil ? [] : Set(
            state.completedExternalIds.union(completedExternalIdsToDismiss)
                .compactMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmptyTodo }
        )
        let newlyDismissed = toDismiss.subtracting(state.dismissedExternalIds)
        if removedPersonalCount == 0 && newlyDismissed.isEmpty && (personalIDs != nil || state.completedExternalIds.isEmpty) {
            return 0
        }
        var next = state
        next.items = remainingItems
        let now = clockMs()
        for item in state.items where selected(item) {
            next.deletedTimestamps[item.id] = modificationTime(after: item, now: now)
        }
        if next.deletedTimestamps.count > Self.maxTrackedExternalIds {
            let recent = next.deletedTimestamps.sorted { $0.value > $1.value }.prefix(Self.maxTrackedExternalIds)
            next.deletedTimestamps = Dictionary(uniqueKeysWithValues: recent.map { ($0.key, $0.value) })
        }
        next.pinnedExternalIds.subtract(toDismiss)
        if personalIDs == nil { next.completedExternalIds = [] }
        next.dismissedExternalIds = Self.capSet(state.dismissedExternalIds.union(toDismiss))
        try commit(next)
        return removedPersonalCount + newlyDismissed.count
    }

    // MARK: - Persistence

    private func commit(_ next: DesktopPersonalTodoState) throws {
        guard !loadFailed else {
            throw DesktopPersonalTodoError.storageFailure("原有待办数据无法读取，请先检查数据文件。")
        }
        if let storageFile {
            let envelope = PersistedPersonalTodoEnvelope(
                version: 1,
                items: next.items,
                pinnedExternalIds: next.pinnedExternalIds.sorted(),
                completedExternalIds: next.completedExternalIds.sorted(),
                dismissedExternalIds: next.dismissedExternalIds.sorted(),
                deletedTimestamps: next.deletedTimestamps.isEmpty ? nil : next.deletedTimestamps
            )
            do {
                try Self.writeAtomically(envelope, to: storageFile)
            } catch {
                throw DesktopPersonalTodoError.storageFailure(error.localizedDescription)
            }
        }
        state = next
    }

    private nonisolated static func loadFromDisk(_ file: URL?) throws -> DesktopPersonalTodoState {
        guard let file else { return DesktopPersonalTodoState() }
        do {
            let data = try Data(contentsOf: file)
            let envelope = try JSONDecoder().decode(PersistedPersonalTodoEnvelope.self, from: data)
            guard envelope.version == 1 else { throw CocoaError(.fileReadCorruptFile) }
            var seen = Set<String>()
            let items = envelope.items.filter { item in
                let cleanId = item.id.trimmingCharacters(in: .whitespacesAndNewlines)
                let cleanTitle = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !cleanId.isEmpty, !cleanTitle.isEmpty else { return false }
                return seen.insert(cleanId).inserted
            }
            return DesktopPersonalTodoState(
                items: Array(items.prefix(maxStoredItems)),
                pinnedExternalIds: capSet(envelope.pinnedExternalIds.compactMap(\.nilIfBlankTodo)),
                completedExternalIds: capSet(envelope.completedExternalIds.compactMap(\.nilIfBlankTodo)),
                dismissedExternalIds: capSet(envelope.dismissedExternalIds.compactMap(\.nilIfBlankTodo)),
                deletedTimestamps: envelope.deletedTimestamps ?? [:]
            )
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return DesktopPersonalTodoState()
        }
    }

    private nonisolated static func writeAtomically(_ envelope: PersistedPersonalTodoEnvelope, to file: URL) throws {
        let directory = file.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let payload = try encoder.encode(envelope)
        let tempURL = directory.appendingPathComponent(".personal-todos-\(UUID().uuidString.lowercased()).tmp")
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

    nonisolated static func localTaskExternalId(_ taskID: UUID) -> String {
        "local:\(taskID.uuidString.lowercased())"
    }

    nonisolated static func collaborationExternalId(_ runID: UUID) -> String {
        "collab:\(runID.uuidString.lowercased())"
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

    private nonisolated static func capSet<S: Sequence>(_ values: S) -> Set<String> where S.Element == String {
        let list = Array(Set(values))
        if list.count <= maxTrackedExternalIds {
            return Set(list)
        }
        return Set(list.sorted().suffix(maxTrackedExternalIds))
    }
}

// MARK: - Action Inbox & Recap Projection (Pure, Zero Engineering Debug Fields)

enum DesktopTaskInboxEntryKind: Equatable, Sendable {
    case personalTodo
    case personalSuggestion
    case personalDone
    case localTask
    case collaborationTask
}

enum DesktopTaskInboxStatusTone: Equatable, Sendable {
    case neutral
    case running
    case attention
    case failed
    case done
}

struct DesktopTaskInboxEntry: Equatable, Identifiable, Sendable {
    let id: String
    let rawId: String
    let kind: DesktopTaskInboxEntryKind
    let title: String
    let subtitle: String?
    let statusBadge: String?
    let statusTone: DesktopTaskInboxStatusTone
    let sourceLabel: String?
    let conversationId: UUID?
    let pinned: Bool
    let completed: Bool
    let canToggleComplete: Bool
    let sortTimestampMs: Int64
    let todoItem: DesktopPersonalTodoItem?

    var isExternal: Bool {
        kind == .localTask || kind == .collaborationTask
    }
}

struct DesktopTaskInboxProjection: Equatable, Sendable {
    static let recentDoneCompactLimit = 5

    let activeItems: [DesktopTaskInboxEntry]
    let suggestedItems: [DesktopTaskInboxEntry]
    let recentDoneItems: [DesktopTaskInboxEntry]
    let badgeCount: Int
    let completedExternalIdsInView: Set<String>

    var isEmpty: Bool {
        activeItems.isEmpty && suggestedItems.isEmpty && recentDoneItems.isEmpty
    }
}

enum DesktopTaskInboxBuilder {
    static func badgeCount(todoState: DesktopPersonalTodoState, agentTasks: [DesktopAgentTask],
        collaborations: [DesktopCollaborationRun]) -> Int {
        func isActive(_ id: String) -> Bool {
            !todoState.dismissedExternalIds.contains(id) && !todoState.completedExternalIds.contains(id)
        }
        return todoState.items.count { !$0.archived && !$0.isDoneBucket && $0.kind != .suggested && !isPlaceholderTitle($0.title) }
            + agentTasks.count {
                $0.status != .cancelled && $0.status != .completed
                    && isActive(DesktopPersonalTodoStore.localTaskExternalId($0.id))
                    && !isPlaceholderTitle(localTitle($0.title))
            }
            + collaborations.count {
                $0.status != .cancelled && $0.status != .completed && $0.status != .partial
                    && isActive(DesktopPersonalTodoStore.collaborationExternalId($0.id))
                    && !isPlaceholderTitle(DesktopPersonalTodoStore.sanitizeSingleLine($0.objective, maxLength: 96))
            }
    }

    private static func localTitle(_ raw: String) -> String {
        let title = raw.replacingOccurrences(
            of: #"^<current_time>[^<\n]+</current_time>\s*"#, with: "", options: .regularExpression
        )
        return DesktopPersonalTodoStore.sanitizeSingleLine(title, maxLength: 96)
    }
    private static let placeholderTitles: Set<String> = [
        "生成回复", "generate reply", "generating reply", "generation", "reply", "工具任务",
    ]
    private static let rawDebugNoiseTokens: [String] = [
        "socket timeout", "timeout has expired", "[url=", "http://", "https://",
        "exception", "stacktrace", "generation ·", "terminal ·", "cleanup",
        "可取消:", "可取消：", "java.", "kotlin.", "kotlinx.", "nsurlerror", "posixerror",
    ]

    static func isPlaceholderTitle(_ raw: String?) -> Bool {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return true
        }
        if placeholderTitles.contains(trimmed.lowercased()) { return true }
        if UUID(uuidString: trimmed) != nil { return true }
        if trimmed.range(of: #"^(?:work|task|run|conv|msg|subagent)[_:-][a-zA-Z0-9_-]{6,}$"#, options: [.regularExpression, .caseInsensitive]) != nil {
            return true
        }
        return false
    }

    static func sanitizeExternalDisplayText(_ raw: String?, maxLength: Int = 96) -> String? {
        guard let raw else { return nil }
        let collapsed = raw.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !collapsed.isEmpty else { return nil }
        let lower = collapsed.lowercased()
        if rawDebugNoiseTokens.contains(where: { lower.contains($0) }) { return nil }
        if collapsed.range(of: #"[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}"#, options: .regularExpression) != nil {
            return nil
        }
        guard collapsed.count > maxLength else { return collapsed }
        return String(collapsed.prefix(max(1, maxLength - 1))).trimmingCharacters(in: .whitespaces) + "…"
    }

    static func resolveReadableSource(
        conversationId: UUID?,
        mainConversationId: UUID?,
        specialistBots: [DesktopSpecialistBot],
        fallbackLabel: String? = nil
    ) -> String? {
        if let conversationId {
            if let bot = specialistBots.first(where: { $0.conversationID == conversationId }) {
                return bot.name
            }
            if let mainConversationId, conversationId == mainConversationId {
                return "主对话"
            }
        }
        if let fallback = fallbackLabel?.trimmingCharacters(in: .whitespacesAndNewlines),
           !fallback.isEmpty, !isPlaceholderTitle(fallback) {
            return fallback
        }
        return nil
    }

    static func formatRelativeTime(timestampMs: Int64, nowMs: Int64 = Int64((Date().timeIntervalSince1970 * 1_000).rounded())) -> String {
        guard timestampMs > 0 else { return "" }
        let diff = max(0, nowMs - timestampMs)
        if diff < 60_000 { return "刚刚" }
        if diff < 3_600_000 { return "\(diff / 60_000) 分钟前" }
        if diff < 86_400_000 { return "\(diff / 3_600_000) 小时前" }
        if diff < 172_800_000 { return "昨天" }
        if diff < 7 * 86_400_000 { return "\(diff / 86_400_000) 天前" }
        let date = Date(timeIntervalSince1970: Double(timestampMs) / 1_000.0)
        let comps = Calendar.current.dateComponents([.month, .day], from: date)
        return "\(comps.month ?? 1)/\(comps.day ?? 1)"
    }

    static func build(
        todoState: DesktopPersonalTodoState,
        agentTasks: [DesktopAgentTask] = [],
        collaborations: [DesktopCollaborationRun] = [],
        mainConversationId: UUID? = nil,
        specialistBots: [DesktopSpecialistBot] = []
    ) -> DesktopTaskInboxProjection {
        var activeList: [DesktopTaskInboxEntry] = []
        var suggestedList: [DesktopTaskInboxEntry] = []
        var doneList: [DesktopTaskInboxEntry] = []
        var completedExternalIds = Set<String>()

        // 1. Personal todos, proactive suggestions, and recorded recap items.
        for item in todoState.items where !item.archived {
            if isPlaceholderTitle(item.title) { continue }
            let validConvId = item.conversationId.flatMap(UUID.init(uuidString:))
            let resolvedSource = resolveReadableSource(
                conversationId: validConvId,
                mainConversationId: mainConversationId,
                specialistBots: specialistBots,
                fallbackLabel: item.sourceLabel
            )
            if item.isDoneBucket {
                let summary = (item.resultSummary.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmptyTodo
                    ?? item.note.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmptyTodo)
                doneList.append(DesktopTaskInboxEntry(
                    id: "todo:\(item.id)",
                    rawId: item.id,
                    kind: .personalDone,
                    title: item.title,
                    subtitle: summary,
                    statusBadge: nil,
                    statusTone: .done,
                    sourceLabel: resolvedSource,
                    conversationId: validConvId,
                    pinned: item.pinned,
                    completed: true,
                    canToggleComplete: true,
                    sortTimestampMs: item.completedAtMs ?? item.updatedAtMs,
                    todoItem: item
                ))
            } else if item.kind == .suggested {
                suggestedList.append(DesktopTaskInboxEntry(
                    id: "todo:\(item.id)",
                    rawId: item.id,
                    kind: .personalSuggestion,
                    title: item.title,
                    subtitle: item.note.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmptyTodo,
                    statusBadge: nil,
                    statusTone: .neutral,
                    sourceLabel: resolvedSource,
                    conversationId: validConvId,
                    pinned: item.pinned,
                    completed: false,
                    canToggleComplete: true,
                    sortTimestampMs: item.updatedAtMs,
                    todoItem: item
                ))
            } else {
                activeList.append(DesktopTaskInboxEntry(
                    id: "todo:\(item.id)",
                    rawId: item.id,
                    kind: .personalTodo,
                    title: item.title,
                    subtitle: item.note.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmptyTodo,
                    statusBadge: nil,
                    statusTone: .neutral,
                    sourceLabel: resolvedSource,
                    conversationId: validConvId,
                    pinned: item.pinned,
                    completed: false,
                    canToggleComplete: true,
                    sortTimestampMs: item.updatedAtMs,
                    todoItem: item
                ))
            }
        }

        // 2. Local agent tasks (strictly filtered for clean human-readable titles, zero raw debug noise).
        for task in agentTasks {
            let extId = DesktopPersonalTodoStore.localTaskExternalId(task.id)
            if todoState.dismissedExternalIds.contains(extId) { continue }
            if task.status == .cancelled { continue }
            let cleanTitle = localTitle(task.title)
            if isPlaceholderTitle(cleanTitle) { continue }

            let isRunning = task.status == .running
            let isBlocked = task.status == .waiting || task.approval != nil
            let isFailed = task.status == .failed || task.status == .interrupted || task.status == .outcomeUnknown
            let isNaturallyCompleted = task.status == .completed
            let isUserCompleted = todoState.completedExternalIds.contains(extId)
            let isCompleted = isNaturallyCompleted || isUserCompleted
            let isPinned = todoState.pinnedExternalIds.contains(extId)
            let ts = Int64((task.updatedAt.timeIntervalSince1970 * 1_000).rounded())
            let convLabel = resolveReadableSource(
                conversationId: task.conversationID,
                mainConversationId: mainConversationId,
                specialistBots: specialistBots
            )
            let sourceLabel = (convLabel != nil && convLabel != "主对话") ? convLabel : "本机"

            if isCompleted {
                // Every chat turn has a journal entry, even a greeting or quick
                // lookup. Only surface distinct work or a user's explicit override.
                guard isUserCompleted || isPinned || task.hasIndependentWork else { continue }
                completedExternalIds.insert(extId)
                doneList.append(DesktopTaskInboxEntry(
                    id: extId,
                    rawId: extId,
                    kind: .localTask,
                    title: cleanTitle,
                    subtitle: sanitizeExternalDisplayText(task.resultText),
                    statusBadge: nil,
                    statusTone: .done,
                    sourceLabel: sourceLabel,
                    conversationId: task.conversationID,
                    pinned: isPinned,
                    completed: true,
                    canToggleComplete: !isNaturallyCompleted,
                    sortTimestampMs: ts,
                    todoItem: nil
                ))
            } else {
                let badge: String
                let tone: DesktopTaskInboxStatusTone
                let subtitle: String
                if isBlocked {
                    badge = "待确认"
                    tone = .attention
                    subtitle = "等你确认一下 · 点击查看"
                } else if isFailed {
                    badge = "未能完成"
                    tone = .failed
                    subtitle = "未能完成 · 可点此查看或清理"
                } else {
                    badge = isRunning ? "进行中" : "待处理"
                    tone = .running
                    subtitle = "正在处理中…"
                }
                activeList.append(DesktopTaskInboxEntry(
                    id: extId,
                    rawId: extId,
                    kind: .localTask,
                    title: cleanTitle,
                    subtitle: subtitle,
                    statusBadge: badge,
                    statusTone: tone,
                    sourceLabel: sourceLabel,
                    conversationId: task.conversationID,
                    pinned: isPinned,
                    completed: false,
                    canToggleComplete: true,
                    sortTimestampMs: ts,
                    todoItem: nil
                ))
            }
        }

        // 3. Collaboration / sub-agent runs.
        for run in collaborations {
            let extId = DesktopPersonalTodoStore.collaborationExternalId(run.id)
            if todoState.dismissedExternalIds.contains(extId) { continue }
            if run.status == .cancelled { continue }
            let cleanTitle = DesktopPersonalTodoStore.sanitizeSingleLine(run.objective, maxLength: 96)
            if isPlaceholderTitle(cleanTitle) { continue }

            let isNaturallyCompleted = run.status == .completed || run.status == .partial
            let isFailed = run.status == .failed || run.status == .timedOut
            let isCompleted = isNaturallyCompleted || todoState.completedExternalIds.contains(extId)
            let isPinned = todoState.pinnedExternalIds.contains(extId)
            let ts = Int64((run.createdAt.timeIntervalSince1970 * 1_000).rounded())
            let convLabel = resolveReadableSource(
                conversationId: run.parentConversationID,
                mainConversationId: mainConversationId,
                specialistBots: specialistBots
            )
            let kindTag = run.isCouncil ? "议会" : "子代理"
            let sourceLabel = (convLabel != nil && convLabel != "主对话") ? "\(convLabel!) · \(kindTag)" : kindTag

            if isCompleted {
                completedExternalIds.insert(extId)
                doneList.append(DesktopTaskInboxEntry(
                    id: extId,
                    rawId: extId,
                    kind: .collaborationTask,
                    title: cleanTitle,
                    subtitle: sanitizeExternalDisplayText(run.finalText),
                    statusBadge: nil,
                    statusTone: .done,
                    sourceLabel: sourceLabel,
                    conversationId: run.parentConversationID,
                    pinned: isPinned,
                    completed: true,
                    canToggleComplete: !isNaturallyCompleted,
                    sortTimestampMs: ts,
                    todoItem: nil
                ))
            } else {
                let badge = isFailed ? "未能完成" : "进行中"
                let tone: DesktopTaskInboxStatusTone = isFailed ? .failed : .running
                let subtitle = isFailed ? "未能完成 · 可点此查看或清理" : "正在协作处理中…"
                activeList.append(DesktopTaskInboxEntry(
                    id: extId,
                    rawId: extId,
                    kind: .collaborationTask,
                    title: cleanTitle,
                    subtitle: subtitle,
                    statusBadge: badge,
                    statusTone: tone,
                    sourceLabel: sourceLabel,
                    conversationId: run.parentConversationID,
                    pinned: isPinned,
                    completed: false,
                    canToggleComplete: true,
                    sortTimestampMs: ts,
                    todoItem: nil
                ))
            }
        }

        let sortRule: (DesktopTaskInboxEntry, DesktopTaskInboxEntry) -> Bool = { lhs, rhs in
            if lhs.pinned != rhs.pinned { return lhs.pinned && !rhs.pinned }
            if lhs.sortTimestampMs != rhs.sortTimestampMs { return lhs.sortTimestampMs > rhs.sortTimestampMs }
            return lhs.id < rhs.id
        }

        let sortedActive = activeList.sorted(by: sortRule)
        let sortedSuggested = suggestedList.sorted(by: sortRule)
        let sortedDone = doneList.sorted(by: sortRule)

        return DesktopTaskInboxProjection(
            activeItems: sortedActive,
            suggestedItems: sortedSuggested,
            recentDoneItems: sortedDone,
            badgeCount: sortedActive.count,
            completedExternalIdsInView: completedExternalIds
        )
    }
}

private extension String {
    var nilIfEmptyTodo: String? { isEmpty ? nil : self }
    var nilIfBlankTodo: String? {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
