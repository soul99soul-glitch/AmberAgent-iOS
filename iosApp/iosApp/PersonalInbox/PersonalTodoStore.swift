import Foundation
import Observation
import os

private let personalTodoLogger = Logger(subsystem: "app.amber.ios", category: "PersonalTodoStore")

/// Semantic bucket for an item persisted in `PersonalTodoStore`:
/// - `todo`: actionable task delegated to or tracked with Amber
/// - `suggested`: overlooked follow-up or proactive idea surfaced by Amber ("为你发现")
/// - `done`: completed milestone recorded directly for recap ("最近做过")
enum PersonalTodoKind: String, Codable, Equatable, CaseIterable, Sendable {
    case todo = "todo"
    case suggested = "suggested"
    case done = "done"

    var wireValue: String { rawValue }

    static func parse(_ raw: String?) -> PersonalTodoKind? {
        guard let normalized = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !normalized.isEmpty else {
            return nil
        }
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

struct PersonalTodoItem: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var title: String
    var note: String = ""
    var kind: PersonalTodoKind = .todo
    var archived: Bool = false
    var completed: Bool = false
    var pinned: Bool = false
    var resultSummary: String = ""
    var createdAtMs: Int64 = 0
    var updatedAtMs: Int64 = 0
    var completedAtMs: Int64? = nil
    var dueAtMs: Int64? = nil
    var remindAtMs: Int64? = nil
    var conversationId: String? = nil
    var sourceLabel: String? = nil

    var isDoneBucket: Bool {
        completed || kind == .done
    }

    init(
        id: String,
        title: String,
        note: String = "",
        kind: PersonalTodoKind = .todo,
        archived: Bool = false,
        completed: Bool = false,
        pinned: Bool = false,
        resultSummary: String = "",
        createdAtMs: Int64 = 0,
        updatedAtMs: Int64 = 0,
        completedAtMs: Int64? = nil,
        dueAtMs: Int64? = nil,
        remindAtMs: Int64? = nil,
        conversationId: String? = nil,
        sourceLabel: String? = nil
    ) {
        self.id = id
        self.title = title
        self.note = note
        self.kind = kind
        self.archived = archived
        self.completed = completed
        self.pinned = pinned
        self.resultSummary = resultSummary
        self.createdAtMs = createdAtMs
        self.updatedAtMs = updatedAtMs
        self.completedAtMs = completedAtMs
        self.dueAtMs = dueAtMs
        self.remindAtMs = remindAtMs
        self.conversationId = conversationId
        self.sourceLabel = sourceLabel
    }

    private enum CodingKeys: String, CodingKey {
        case id, title, note, kind, archived, completed, pinned, resultSummary
        case createdAtMs, updatedAtMs, completedAtMs, dueAtMs, remindAtMs, conversationId, sourceLabel
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        title = try container.decode(String.self, forKey: .title)
        note = try container.decodeIfPresent(String.self, forKey: .note) ?? ""
        kind = try container.decodeIfPresent(PersonalTodoKind.self, forKey: .kind) ?? .todo
        archived = try container.decodeIfPresent(Bool.self, forKey: .archived) ?? false
        completed = try container.decodeIfPresent(Bool.self, forKey: .completed) ?? false
        pinned = try container.decodeIfPresent(Bool.self, forKey: .pinned) ?? false
        resultSummary = try container.decodeIfPresent(String.self, forKey: .resultSummary) ?? ""
        createdAtMs = try container.decodeIfPresent(Int64.self, forKey: .createdAtMs) ?? 0
        updatedAtMs = try container.decodeIfPresent(Int64.self, forKey: .updatedAtMs) ?? 0
        completedAtMs = try container.decodeIfPresent(Int64.self, forKey: .completedAtMs)
        dueAtMs = try container.decodeIfPresent(Int64.self, forKey: .dueAtMs)
        remindAtMs = try container.decodeIfPresent(Int64.self, forKey: .remindAtMs)
        conversationId = try container.decodeIfPresent(String.self, forKey: .conversationId)
        sourceLabel = try container.decodeIfPresent(String.self, forKey: .sourceLabel)
    }
}

struct PersonalTodoState: Equatable, Sendable {
    var items: [PersonalTodoItem] = []
    var pinnedExternalIds: [String] = []
    var completedExternalIds: [String] = []
    var dismissedExternalIds: [String] = []
    var deletedTimestamps: [String: Int64] = [:]
    var suppressedFingerprints: [String: Int64] = [:]

    var pinnedExternalSet: Set<String> { Set(pinnedExternalIds) }
    var completedExternalSet: Set<String> { Set(completedExternalIds) }
    var dismissedExternalSet: Set<String> { Set(dismissedExternalIds) }
}

private struct PersistedPersonalTodoEnvelope: Codable {
    var version: Int = 1
    var items: [PersonalTodoItem] = []
    var pinnedExternalIds: [String] = []
    var completedExternalIds: [String] = []
    var dismissedExternalIds: [String] = []
    var deletedTimestamps: [String: Int64]? = nil
    var suppressedFingerprints: [String: Int64]? = nil
}

enum PersonalTodoStoreError: LocalizedError, Equatable {
    case emptyTitle
    case storageWriteFailed(String)

    var errorDescription: String? {
        switch self {
        case .emptyTitle:
            return "待办标题不能为空"
        case .storageWriteFailed(let detail):
            return "未能保存待办：\(detail)"
        }
    }
}

/// Atomic JSON file-backed store for user/agent to-dos, proactive suggestions, completed recap items,
/// and persistent user overrides (pin / complete / dismiss) on aggregated external tasks.
/// Never stores payloads in `UserDefaults`.
@MainActor
@Observable
final class PersonalTodoStore {
    static let shared = PersonalTodoStore()

    static let directoryName = "personal_todos"
    static let fileName = "personal_todos.json"
    nonisolated static let maxTitleLength = 140
    static let maxNoteLength = 600
    static let maxSummaryLength = 240
    static let maxSourceLabelLength = 48
    static let maxStoredItems = 300
    static let maxRetainedSuggestions = 20
    static let suggestionRetentionDays: Int64 = 7
    nonisolated static let maxTrackedExternalIds = 500

    private(set) var state: PersonalTodoState = PersonalTodoState()
    private(set) var revision: Int = 0

    @ObservationIgnored private let storageFileURL: URL?
    @ObservationIgnored private var storageLoadError: String?
    @ObservationIgnored private let clock: () -> Int64
    @ObservationIgnored private let idGenerator: () -> String

    init(
        storageFileURL: URL? = PersonalTodoStore.defaultStorageFileURL(),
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
            personalTodoLogger.warning("Could not load persisted personal todos: \(error.localizedDescription, privacy: .public)")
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

    static func cloudExternalId(_ workItemId: String) -> String { "cloud:\(workItemId)" }
    static func macExternalId(_ workItemId: String) -> String { "mac:\(workItemId)" }
    static func localExternalId(_ workItemId: String) -> String { "local:\(workItemId)" }
    static func subAgentExternalId(_ taskId: String, createdAtMs: Int64) -> String { "subagent:\(taskId):\(createdAtMs)" }

    func list() -> [PersonalTodoItem] {
        state.items.filter { !$0.archived }
    }

    func findById(_ id: String?) -> PersonalTodoItem? {
        guard let clean = id?.trimmingCharacters(in: .whitespacesAndNewlines), !clean.isEmpty else {
            return nil
        }
        return state.items.first { $0.id == clean }
    }

    @discardableResult
    func add(
        title: String,
        note: String = "",
        kind: PersonalTodoKind = .todo,
        resultSummary: String = "",
        pinned: Bool = false,
        dueAtMs: Int64? = nil,
        remindAtMs: Int64? = nil,
        conversationId: String? = nil,
        sourceLabel: String? = nil
    ) throws -> PersonalTodoItem {
        let cleanTitle = Self.sanitizeSingleLine(title, maxLength: Self.maxTitleLength)
        guard !cleanTitle.isEmpty else {
            throw PersonalTodoStoreError.emptyTitle
        }
        let cleanNote = Self.sanitizeMultiLine(note, maxLength: Self.maxNoteLength)
        let cleanSummary = Self.sanitizeSingleLine(resultSummary, maxLength: Self.maxSummaryLength)
        let cleanConvId = conversationId?.trimmingCharacters(in: .whitespacesAndNewlines)
            .nilIfBlank
        let cleanSource = sourceLabel?.trimmingCharacters(in: .whitespacesAndNewlines)
            .nilIfBlank
            .map { String($0.prefix(Self.maxSourceLabelLength)) }
        let now = clock()
        let isDone = kind == .done
        let item = PersonalTodoItem(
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
            dueAtMs: dueAtMs,
            remindAtMs: remindAtMs,
            conversationId: cleanConvId,
            sourceLabel: cleanSource
        )
        var next = state
        next.items = Array(([item] + next.items).prefix(Self.maxStoredItems))
        try commit(next)
        notifyTimedTodoSavedIfNeeded(item)
        return item
    }

    func suppress(_ fingerprint: String, days: Int, nowMs: Int64? = nil) {
        let clean = fingerprint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, days > 0 else { return }
        let now = nowMs ?? clock()
        let expiresAt = now + Int64(days) * 86_400_000
        var next = state
        let existing = next.suppressedFingerprints[clean] ?? 0
        guard expiresAt > existing else { return }
        next.suppressedFingerprints[clean] = expiresAt
        do {
            try commit(next, nowMs: now)
        } catch {
            personalTodoLogger.error("Failed to persist suppress: \(error.localizedDescription, privacy: .public)")
        }
    }

    func isSuppressed(_ fingerprint: String, nowMs: Int64? = nil) -> Bool {
        let clean = fingerprint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, let expiresAt = state.suppressedFingerprints[clean] else { return false }
        let now = nowMs ?? clock()
        return expiresAt > now
    }

    func hasRecentItem(fingerprint: String, withinDays days: Int = 14, nowMs: Int64? = nil) -> Bool {
        let clean = fingerprint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return false }
        let now = nowMs ?? clock()
        let cutoff = now - Int64(days) * 86_400_000
        return state.items.contains { item in
            guard TaskCaptureContract.fingerprint(item.title) == clean else { return false }
            let ts = max(item.completedAtMs ?? 0, max(item.updatedAtMs, item.createdAtMs))
            return ts >= cutoff
        }
    }

    @discardableResult
    func capture(
        _ title: String,
        bucket: TaskCaptureBucket,
        conversationId: String? = nil,
        sourceLabel: String? = nil,
        note: String = "",
        dueAtMs: Int64? = nil,
        remindAtMs: Int64? = nil,
        nowMs: Int64? = nil
    ) -> PersonalTodoItem? {
        guard bucket != .drop else { return nil }
        let cleanTitle = Self.sanitizeSingleLine(title, maxLength: Self.maxTitleLength)
        guard !cleanTitle.isEmpty else { return nil }
        let fp = TaskCaptureContract.fingerprint(cleanTitle)
        guard !fp.isEmpty else { return nil }
        let now = nowMs ?? clock()

        switch bucket {
        case .drop:
            return nil
        case .todo:
            if let existingIndex = state.items.firstIndex(where: {
                !$0.archived && !$0.isDoneBucket && $0.kind == .todo && TaskCaptureContract.fingerprint($0.title) == fp
            }) {
                var next = state
                var updated = next.items[existingIndex]
                updated.updatedAtMs = modificationTime(after: updated, now: now)
                if let dueAtMs, updated.dueAtMs == nil {
                    updated.dueAtMs = dueAtMs
                }
                if let remindAtMs, updated.remindAtMs == nil {
                    updated.remindAtMs = remindAtMs
                }
                next.items[existingIndex] = updated
                do {
                    try commit(next, nowMs: now)
                    notifyTimedTodoSavedIfNeeded(updated)
                } catch {
                    personalTodoLogger.error("Failed to merge captured todo: \(error.localizedDescription, privacy: .public)")
                }
                return nil
            }
            let cleanNote = Self.sanitizeMultiLine(note, maxLength: Self.maxNoteLength)
            let cleanConvId = conversationId?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfBlank
            let cleanSource = sourceLabel?.trimmingCharacters(in: .whitespacesAndNewlines)
                .nilIfBlank
                .map { String($0.prefix(Self.maxSourceLabelLength)) }
            let item = PersonalTodoItem(
                id: idGenerator(),
                title: cleanTitle,
                note: cleanNote,
                kind: .todo,
                completed: false,
                pinned: false,
                resultSummary: "",
                createdAtMs: now,
                updatedAtMs: now,
                completedAtMs: nil,
                dueAtMs: dueAtMs,
                remindAtMs: remindAtMs,
                conversationId: cleanConvId,
                sourceLabel: cleanSource
            )
            var next = state
            next.items = Array(([item] + next.items).prefix(Self.maxStoredItems))
            do {
                try commit(next, nowMs: now)
                notifyTimedTodoSavedIfNeeded(item)
                return item
            } catch {
                personalTodoLogger.error("Failed to persist captured todo: \(error.localizedDescription, privacy: .public)")
                return nil
            }
        case .suggested:
            if isSuppressed(fp, nowMs: now) { return nil }
            if hasRecentItem(fingerprint: fp, withinDays: 14, nowMs: now) { return nil }
            let cleanNote = Self.sanitizeMultiLine(note, maxLength: Self.maxNoteLength)
            let cleanConvId = conversationId?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfBlank
            let cleanSource = sourceLabel?.trimmingCharacters(in: .whitespacesAndNewlines)
                .nilIfBlank
                .map { String($0.prefix(Self.maxSourceLabelLength)) }
            let item = PersonalTodoItem(
                id: idGenerator(),
                title: cleanTitle,
                note: cleanNote,
                kind: .suggested,
                completed: false,
                pinned: false,
                resultSummary: "",
                createdAtMs: now,
                updatedAtMs: now,
                completedAtMs: nil,
                dueAtMs: dueAtMs,
                remindAtMs: remindAtMs,
                conversationId: cleanConvId,
                sourceLabel: cleanSource
            )
            var next = state
            next.items = Array(([item] + next.items).prefix(Self.maxStoredItems))
            do {
                try commit(next, nowMs: now)
                notifyTimedTodoSavedIfNeeded(item)
                return item
            } catch {
                personalTodoLogger.error("Failed to persist captured suggestion: \(error.localizedDescription, privacy: .public)")
                return nil
            }
        }
    }

    @discardableResult
    func setCompleted(
        id: String,
        completed: Bool,
        resultSummary: String? = nil
    ) -> PersonalTodoItem? {
        guard let index = state.items.firstIndex(where: { $0.id == id }) else {
            return nil
        }
        let existing = state.items[index]
        let now = modificationTime(after: existing, now: clock())
        let resolvedSummary: String = {
            if let raw = resultSummary {
                let clean = Self.sanitizeSingleLine(raw, maxLength: Self.maxSummaryLength)
                if !clean.isEmpty { return clean }
            }
            return existing.resultSummary
        }()
        let resolvedKind: PersonalTodoKind = (!completed && existing.kind == .done) ? .todo : existing.kind
        let updated = PersonalTodoItem(
            id: existing.id,
            title: existing.title,
            note: existing.note,
            kind: resolvedKind,
            archived: existing.archived,
            completed: completed,
            pinned: existing.pinned,
            resultSummary: resolvedSummary,
            createdAtMs: existing.createdAtMs,
            updatedAtMs: now,
            completedAtMs: completed ? now : nil,
            dueAtMs: existing.dueAtMs,
            remindAtMs: existing.remindAtMs,
            conversationId: existing.conversationId,
            sourceLabel: existing.sourceLabel
        )
        var next = state
        next.items[index] = updated
        do {
            try commit(next)
            return updated
        } catch {
            personalTodoLogger.error("Failed to persist setCompleted: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    @discardableResult
    func toggleCompleted(id: String) -> PersonalTodoItem? {
        guard let existing = state.items.first(where: { $0.id == id }) else { return nil }
        return setCompleted(id: id, completed: !existing.isDoneBucket)
    }

    @discardableResult
    func completeByQuery(
        id: String? = nil,
        title: String? = nil,
        completed: Bool = true,
        resultSummary: String? = nil
    ) -> PersonalTodoItem? {
        let items = list()
        let cleanId = id?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfBlank
        let cleanTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfBlank

        let target: PersonalTodoItem? = {
            if let targetId = cleanId,
               let byId = items.first(where: { $0.id == targetId }) {
                return byId
            }
            if let query = cleanTitle {
                return items.first(where: { $0.title.caseInsensitiveCompare(query) == .orderedSame && $0.isDoneBucket != completed })
                    ?? items.first(where: { $0.title.caseInsensitiveCompare(query) == .orderedSame })
                    ?? items.first(where: { $0.title.localizedCaseInsensitiveContains(query) && $0.isDoneBucket != completed })
                    ?? items.first(where: { $0.title.localizedCaseInsensitiveContains(query) })
            }
            return nil
        }()

        guard let target else { return nil }
        return setCompleted(id: target.id, completed: completed, resultSummary: resultSummary)
    }

    func update(id: String, title: String? = nil, note: String? = nil, pinned: Bool? = nil,
                archived: Bool? = nil, dueAtMs: Int64?? = nil, remindAtMs: Int64?? = nil) throws -> PersonalTodoItem? {
        guard let index = state.items.firstIndex(where: { $0.id == id }) else { return nil }
        let old = state.items[index]
        var item = old
        if let title {
            item.title = Self.sanitizeSingleLine(title, maxLength: Self.maxTitleLength)
            guard !item.title.isEmpty else { throw PersonalTodoStoreError.emptyTitle }
        }
        if let note { item.note = Self.sanitizeMultiLine(note, maxLength: Self.maxNoteLength) }
        if let dueAtMs { item.dueAtMs = dueAtMs }
        if let remindAtMs { item.remindAtMs = remindAtMs }
        if let pinned { item.pinned = pinned }
        if let archived {
            // Explicitly restoring a suggestion accepts it as a regular task.
            if old.archived && !archived && item.kind == .suggested { item.kind = .todo }
            item.archived = archived
        }
        guard old != item else { return old }
        item.updatedAtMs = modificationTime(after: old, now: clock())
        var next = state
        next.items[index] = item
        try commit(next)
        if old.dueAtMs != item.dueAtMs || old.remindAtMs != item.remindAtMs { notifyTimedTodoSavedIfNeeded(item) }
        return findById(id)
    }

    @discardableResult
    func togglePinned(id: String) -> PersonalTodoItem? {
        guard let index = state.items.firstIndex(where: { $0.id == id }) else { return nil }
        var updated = state.items[index]
        updated.pinned.toggle()
        updated.updatedAtMs = modificationTime(after: updated, now: clock())
        var next = state
        next.items[index] = updated
        do {
            try commit(next)
            return updated
        } catch {
            personalTodoLogger.error("Failed to persist togglePinned: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    @discardableResult
    func adoptAndAttachConversation(
        id: String,
        conversationId: String,
        sourceLabel: String? = nil
    ) -> PersonalTodoItem? {
        guard let index = state.items.firstIndex(where: { $0.id == id }),
              let cleanConvId = conversationId.trimmingCharacters(in: .whitespacesAndNewlines).nilIfBlank else {
            return nil
        }
        let cleanSource = sourceLabel?.trimmingCharacters(in: .whitespacesAndNewlines)
            .nilIfBlank
            .map { String($0.prefix(Self.maxSourceLabelLength)) }
        var updated = state.items[index]
        updated.kind = .todo
        updated.completed = false
        updated.completedAtMs = nil
        updated.conversationId = cleanConvId
        if let cleanSource {
            updated.sourceLabel = cleanSource
        }
        updated.updatedAtMs = modificationTime(after: updated, now: clock())
        var next = state
        next.items[index] = updated
        do {
            try commit(next)
            return updated
        } catch {
            personalTodoLogger.error("Failed to persist adoptAndAttachConversation: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    @discardableResult
    func delete(id: String) -> PersonalTodoItem? {
        guard let existing = state.items.first(where: { $0.id == id }) else { return nil }
        let now = clock()
        var next = state
        next.items.removeAll { $0.id == id }
        next.deletedTimestamps[id] = modificationTime(after: existing, now: now)
        let fp = TaskCaptureContract.fingerprint(existing.title)
        if !fp.isEmpty {
            if existing.kind == .suggested {
                let expiresAt = now + 30 * 86_400_000
                next.suppressedFingerprints[fp] = max(next.suppressedFingerprints[fp] ?? 0, expiresAt)
            } else if existing.kind == .todo && existing.sourceLabel == "语音通话" {
                let expiresAt = now + 14 * 86_400_000
                next.suppressedFingerprints[fp] = max(next.suppressedFingerprints[fp] ?? 0, expiresAt)
            }
        }
        if next.deletedTimestamps.count > Self.maxTrackedExternalIds {
            let trimmed = next.deletedTimestamps.sorted { $0.value > $1.value }.prefix(Self.maxTrackedExternalIds)
            next.deletedTimestamps = Dictionary(uniqueKeysWithValues: trimmed.map { ($0.key, $0.value) })
        }
        do {
            try commit(next)
            return existing
        } catch {
            personalTodoLogger.error("Failed to persist delete: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    private func modificationTime(after item: PersonalTodoItem, now: Int64) -> Int64 {
        let previous = max(item.updatedAtMs, item.createdAtMs)
        return max(now, previous == Int64.max ? previous : previous + 1)
    }

    private func notifyTimedTodoSavedIfNeeded(_ item: PersonalTodoItem) {
        guard !item.archived, !item.isDoneBucket, item.dueAtMs != nil || item.remindAtMs != nil else { return }
        if self === Self.shared {
            ProactiveInsightSignalBridge.shared.startObserving()
        }
        NotificationCenter.default.post(
            name: .amberPersonalTodoTimedItemSaved,
            object: self,
            userInfo: [ProactiveInsightSignalBridge.todoItemUserInfoKey: item]
        )
    }

    /// Exports active items and tombstones for Wave 2 `/v2/todos/batch` LWW sync.
    func exportSyncItems(deviceId: String) -> [IOSSyncTodoItem] {
        var result: [IOSSyncTodoItem] = state.items.map { item in
            IOSSyncTodoItem(
                id: item.id,
                title: item.title,
                notes: item.note.isEmpty ? nil : item.note,
                status: item.archived ? "archived" : item.isDoneBucket ? "done" : "open",
                dueAtMs: item.dueAtMs,
                remindAtMs: item.remindAtMs,
                priority: item.pinned ? 1 : nil,
                sourceDeviceId: deviceId,
                updatedAtMs: item.updatedAtMs > 0 ? item.updatedAtMs : item.createdAtMs,
                deletedAtMs: nil
            )
        }
        let activeIds = Set(state.items.map(\.id))
        for (deletedId, deletedAtMs) in state.deletedTimestamps where !activeIds.contains(deletedId) {
            result.append(
                IOSSyncTodoItem(
                    id: deletedId,
                    title: "",
                    notes: nil,
                    status: "archived",
                    dueAtMs: nil,
                    remindAtMs: nil,
                    priority: nil,
                    sourceDeviceId: deviceId,
                    updatedAtMs: deletedAtMs,
                    deletedAtMs: deletedAtMs
                )
            )
        }
        return result
    }

    /// Applies LWW merge from `/v2/todos` or `/v2/todos/batch` response into local store.
    func mergeSyncedItems(_ remoteItems: [IOSSyncTodoItem]) throws {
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
                let archived = remote.status == "archived"
                let isDone = remote.status == "done" || (archived && localItem?.isDoneBucket == true)
                let updatedItem = PersonalTodoItem(
                    id: cleanId,
                    title: cleanTitle,
                    note: Self.sanitizeMultiLine(remote.notes ?? "", maxLength: Self.maxNoteLength),
                    kind: localItem.map {
                        if $0.archived && !archived && $0.kind == .suggested { return .todo }
                        return !isDone && $0.kind == .done ? .todo : $0.kind
                    } ?? (isDone ? .done : .todo),
                    archived: archived,
                    completed: isDone,
                    pinned: (remote.priority ?? 0) > 0,
                    resultSummary: localItem?.resultSummary ?? "",
                    createdAtMs: localItem?.createdAtMs ?? remote.updatedAtMs,
                    updatedAtMs: remote.updatedAtMs,
                    completedAtMs: isDone ? (localItem?.completedAtMs ?? remote.updatedAtMs) : nil,
                    dueAtMs: remote.dueAtMs ?? (remoteModified == localModified ? localItem?.dueAtMs : nil),
                    remindAtMs: remote.remindAtMs ?? (remoteModified == localModified ? localItem?.remindAtMs : nil),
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
    func toggleExternalPinned(_ externalId: String) -> Bool {
        guard let key = externalId.trimmingCharacters(in: .whitespacesAndNewlines).nilIfBlank else {
            return false
        }
        var next = state
        let nowPinned: Bool
        if let idx = next.pinnedExternalIds.firstIndex(of: key) {
            next.pinnedExternalIds.remove(at: idx)
            nowPinned = false
        } else {
            next.pinnedExternalIds = Self.capOrderedUnique(next.pinnedExternalIds + [key])
            nowPinned = true
        }
        try? commit(next)
        return nowPinned
    }

    @discardableResult
    func setExternalCompleted(_ externalId: String, completed: Bool) -> Bool {
        guard let key = externalId.trimmingCharacters(in: .whitespacesAndNewlines).nilIfBlank else {
            return false
        }
        var next = state
        let currentlyCompleted = next.completedExternalSet.contains(key)
        if completed && !currentlyCompleted {
            next.completedExternalIds = Self.capOrderedUnique(next.completedExternalIds + [key])
            try? commit(next)
        } else if !completed && currentlyCompleted {
            next.completedExternalIds.removeAll { $0 == key }
            try? commit(next)
        }
        return completed
    }

    @discardableResult
    func toggleExternalCompleted(_ externalId: String) -> Bool {
        guard let key = externalId.trimmingCharacters(in: .whitespacesAndNewlines).nilIfBlank else {
            return false
        }
        let currentlyCompleted = state.completedExternalSet.contains(key)
        return setExternalCompleted(key, completed: !currentlyCompleted)
    }

    @discardableResult
    func dismissExternal(_ externalId: String) -> Bool {
        guard let key = externalId.trimmingCharacters(in: .whitespacesAndNewlines).nilIfBlank else {
            return false
        }
        guard !state.dismissedExternalSet.contains(key) else { return false }
        var next = state
        next.dismissedExternalIds = Self.capOrderedUnique(next.dismissedExternalIds + [key])
        next.pinnedExternalIds.removeAll { $0 == key }
        next.completedExternalIds.removeAll { $0 == key }
        try? commit(next)
        return true
    }

    @discardableResult
    func clearCompleted(completedExternalIdsToDismiss: Set<String> = []) -> Int {
        (try? clearCompletedAndPersist(completedExternalIdsToDismiss: completedExternalIdsToDismiss)) ?? 0
    }

    func clearCompletedAndPersist(completedExternalIdsToDismiss: Set<String> = []) throws -> Int {
        let current = state
        let remainingItems = current.items.filter { $0.archived || !$0.isDoneBucket }
        let removedPersonalCount = current.items.count - remainingItems.count
        let toDismiss = Set(current.completedExternalIds)
            .union(completedExternalIdsToDismiss)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let newlyDismissed = toDismiss.filter { !current.dismissedExternalSet.contains($0) }
        if removedPersonalCount == 0 && newlyDismissed.isEmpty && current.completedExternalIds.isEmpty {
            return 0
        }
        var next = current
        next.items = remainingItems
        let now = clock()
        for item in current.items where !item.archived && item.isDoneBucket {
            next.deletedTimestamps[item.id] = modificationTime(after: item, now: now)
        }
        if next.deletedTimestamps.count > Self.maxTrackedExternalIds {
            let recent = next.deletedTimestamps.sorted { $0.value > $1.value }.prefix(Self.maxTrackedExternalIds)
            next.deletedTimestamps = Dictionary(uniqueKeysWithValues: recent.map { ($0.key, $0.value) })
        }
        let toDismissSet = Set(toDismiss)
        next.pinnedExternalIds.removeAll { toDismissSet.contains($0) }
        next.completedExternalIds = []
        next.dismissedExternalIds = Self.capOrderedUnique(current.dismissedExternalIds + Array(toDismissSet).sorted())
        try commit(next)
        return removedPersonalCount + newlyDismissed.count
    }

    // MARK: - Persistence (Atomic File Write)

    private static func loadFromDisk(fileURL: URL?) throws -> PersonalTodoState {
        guard let fileURL else { return PersonalTodoState() }
        do {
            let data = try Data(contentsOf: fileURL)
            let envelope = try JSONDecoder().decode(PersistedPersonalTodoEnvelope.self, from: data)
            var seenIds = Set<String>()
            let items = envelope.items.filter { item in
                let cleanId = item.id.trimmingCharacters(in: .whitespacesAndNewlines)
                let cleanTitle = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
                return !cleanId.isEmpty && !cleanTitle.isEmpty && seenIds.insert(cleanId).inserted
            }
            return PersonalTodoState(
                items: Array(items.prefix(maxStoredItems)),
                pinnedExternalIds: capOrderedUnique(envelope.pinnedExternalIds),
                completedExternalIds: capOrderedUnique(envelope.completedExternalIds),
                dismissedExternalIds: capOrderedUnique(envelope.dismissedExternalIds),
                deletedTimestamps: envelope.deletedTimestamps ?? [:],
                suppressedFingerprints: envelope.suppressedFingerprints ?? [:]
            )
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return PersonalTodoState()
        }
    }

    private func commit(_ rawNext: PersonalTodoState, nowMs: Int64? = nil) throws {
        if let storageLoadError {
            throw PersonalTodoStoreError.storageWriteFailed(storageLoadError)
        }
        var next = rawNext
        let now = nowMs ?? clock()
        let suggestionCutoffMs = now - Self.suggestionRetentionDays * 86_400_000

        if !next.suppressedFingerprints.isEmpty {
            next.suppressedFingerprints = next.suppressedFingerprints.filter { $0.value > now }
        }

        var activeSuggestions: [PersonalTodoItem] = []
        var removedIds = Set<String>()
        for item in next.items where !item.archived && item.kind == .suggested && !item.isDoneBucket {
            let createdRef = item.createdAtMs > 0 ? item.createdAtMs : item.updatedAtMs
            if createdRef > 0 && createdRef < suggestionCutoffMs {
                removedIds.insert(item.id)
                next.deletedTimestamps[item.id] = modificationTime(after: item, now: now)
            } else {
                activeSuggestions.append(item)
            }
        }
        if activeSuggestions.count > Self.maxRetainedSuggestions {
            let newestOrder = activeSuggestions.sorted { lhs, rhs in
                let lhsTs = lhs.createdAtMs > 0 ? lhs.createdAtMs : lhs.updatedAtMs
                let rhsTs = rhs.createdAtMs > 0 ? rhs.createdAtMs : rhs.updatedAtMs
                if lhsTs != rhsTs { return lhsTs > rhsTs }
                return lhs.id < rhs.id
            }
            let keptSuggestionIds = Set(newestOrder.prefix(Self.maxRetainedSuggestions).map(\.id))
            for item in activeSuggestions where !keptSuggestionIds.contains(item.id) {
                removedIds.insert(item.id)
                next.deletedTimestamps[item.id] = modificationTime(after: item, now: now)
            }
        }
        if !removedIds.isEmpty {
            next.items.removeAll { removedIds.contains($0.id) }
        }
        if next.deletedTimestamps.count > Self.maxTrackedExternalIds {
            let recent = next.deletedTimestamps.sorted { $0.value > $1.value }.prefix(Self.maxTrackedExternalIds)
            next.deletedTimestamps = Dictionary(uniqueKeysWithValues: recent.map { ($0.key, $0.value) })
        }

        if let fileURL = storageFileURL {
            do {
                let dir = fileURL.deletingLastPathComponent()
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                let envelope = PersistedPersonalTodoEnvelope(
                    version: 1,
                    items: next.items,
                    pinnedExternalIds: next.pinnedExternalIds,
                    completedExternalIds: next.completedExternalIds,
                    dismissedExternalIds: next.dismissedExternalIds,
                    deletedTimestamps: next.deletedTimestamps.isEmpty ? nil : next.deletedTimestamps,
                    suppressedFingerprints: next.suppressedFingerprints.isEmpty ? nil : next.suppressedFingerprints
                )
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys]
                let data = try encoder.encode(envelope)
                try data.write(to: fileURL, options: .atomic)
            } catch {
                throw PersonalTodoStoreError.storageWriteFailed(error.localizedDescription)
            }
        }
        state = next
        revision &+= 1
    }

    // MARK: - Sanitization

    nonisolated static func sanitizeSingleLine(_ raw: String, maxLength: Int) -> String {
        let collapsed = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        guard collapsed.count > maxLength else { return collapsed }
        return String(collapsed.prefix(max(1, maxLength - 1))).trimmingCharacters(in: .whitespaces) + "…"
    }

    nonisolated static func sanitizeMultiLine(_ raw: String, maxLength: Int) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > maxLength else { return trimmed }
        return String(trimmed.prefix(max(1, maxLength - 1))).trimmingCharacters(in: .whitespacesAndNewlines) + "…"
    }

    private nonisolated static func capOrderedUnique(_ values: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for raw in values {
            let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty, seen.insert(clean).inserted else { continue }
            result.append(clean)
        }
        if result.count <= maxTrackedExternalIds {
            return result
        }
        return Array(result.suffix(maxTrackedExternalIds))
    }
}
