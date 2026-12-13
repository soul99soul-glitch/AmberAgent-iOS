import CryptoKit
import Foundation
import Observation
#if os(macOS)
import AppKit
#else
import UIKit
#endif

struct IOSIntelligentUISource: Codable, Hashable, Sendable {
    let conversationID: String
    let messageID: String
    let textPartIndex: Int
    let cardID: String
}

struct IOSIntelligentUIDraft: Codable, Equatable, Sendable {
    var selectedOptionID: String?
    var values: [String: String]
    let definitionFingerprint: String
    let revision: Int
}

private struct IOSIntelligentUIStoredState: Codable, Sendable {
    struct Record: Codable, Sendable {
        let source: IOSIntelligentUISource
        let draft: IOSIntelligentUIDraft
    }

    struct GenUIRecord: Codable, Sendable {
        let source: GenUINativeSource
        let draft: GenUINativeDraft
    }

    struct GenUIHeightRecord: Codable, Sendable {
        let key: GenUINativeHeightKey
        let height: Double
    }

    var revision: Int = 0
    var records: [Record] = []
    var activeSources: [String: IOSIntelligentUISource] = [:]
    var genUiRecords: [GenUIRecord]? = nil
    var genUiHeights: [GenUIHeightRecord]? = nil
}

private struct IOSIntelligentUIStorageError: LocalizedError, Sendable {
    let message: String
    var errorDescription: String? { message }
}

/// Only this actor performs writes. A queued older snapshot cannot replace newer state.
private actor IOSIntelligentUIStateWriter {
    private let fileURL: URL
    private var loadFailure: String?
    private var writtenRevision: Int

    init(fileURL: URL, writtenRevision: Int, loadFailure: String?) {
        self.fileURL = fileURL
        self.writtenRevision = writtenRevision
        self.loadFailure = loadFailure
    }

    func applyHydratedState(writtenRevision: Int, loadFailure: String?) {
        self.writtenRevision = max(self.writtenRevision, writtenRevision)
        if let loadFailure {
            self.loadFailure = loadFailure
        }
    }

    func write(_ state: IOSIntelligentUIStoredState) throws {
        if let loadFailure { throw IOSIntelligentUIStorageError(message: loadFailure) }
        guard state.revision > writtenRevision else { return }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(state)
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try data.write(to: fileURL, options: [.atomic])
        writtenRevision = state.revision
    }
}

/// App-owned local drafts; submitted snapshots belong to conversation messages.
@MainActor
@Observable
final class IOSIntelligentUIStateStore {
    private(set) var revision = 0
    private(set) var storageError: String?

    private var drafts: [IOSIntelligentUISource: IOSIntelligentUIDraft] = [:]
    private var activeSources: [String: IOSIntelligentUISource] = [:]
    private var genUiDrafts: [GenUINativeSource: GenUINativeDraft] = [:]
    private var genUiHeights: [GenUINativeHeightKey: Double] = [:]
    @ObservationIgnored private let writer: IOSIntelligentUIStateWriter?
    @ObservationIgnored private var hydrationTask: Task<Void, Never>?
    @ObservationIgnored private var pendingWriteTask: Task<Void, Never>?
    @ObservationIgnored nonisolated(unsafe) private var backgroundObserver: NSObjectProtocol?
    private var fingerprints: [IOSIntelligentUISource: (
        definition: IOSIntelligentUICardDefinition, fingerprint: String
    )] = [:]

    private static func isTemporaryTestURL(_ url: URL) -> Bool {
        let tempPath = FileManager.default.temporaryDirectory.standardizedFileURL.path
        let targetPath = url.standardizedFileURL.path
        return targetPath.hasPrefix(tempPath)
            || targetPath.hasPrefix("/private\(tempPath)")
            || targetPath.contains("/tmp/")
    }

    /// Loading occurs off the main thread for app storage, never in a view body.
    init(fileURL: URL? = nil, asyncInitialLoad: Bool? = nil) {
        guard let fileURL else {
            writer = nil
            return
        }
        let useAsyncLoad = asyncInitialLoad ?? !Self.isTemporaryTestURL(fileURL)
        if useAsyncLoad {
            let writerInstance = IOSIntelligentUIStateWriter(
                fileURL: fileURL, writtenRevision: 0, loadFailure: nil
            )
            self.writer = writerInstance
            startAsyncHydration(fileURL: fileURL, writer: writerInstance)
            #if os(macOS)
            let backgroundNotification = NSApplication.didResignActiveNotification
            #else
            let backgroundNotification = UIApplication.didEnterBackgroundNotification
            #endif
            backgroundObserver = NotificationCenter.default.addObserver(
                forName: backgroundNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    try? await self?.flush()
                }
            }
            return
        }
        var loaded = IOSIntelligentUIStoredState()
        var failure: String?
        if FileManager.default.fileExists(atPath: fileURL.path) {
            do {
                loaded = try JSONDecoder().decode(
                    IOSIntelligentUIStoredState.self, from: Data(contentsOf: fileURL)
                )
                var restored: [IOSIntelligentUISource: IOSIntelligentUIDraft] = [:]
                for record in loaded.records {
                    guard restored[record.source] == nil else {
                        throw IOSIntelligentUIStorageError(message: "任务卡草稿包含重复来源。")
                    }
                    restored[record.source] = record.draft
                }
                drafts = restored
                activeSources = loaded.activeSources.filter { conversationID, source in
                    source.conversationID == conversationID && restored[source] != nil
                }
                if let storedGenUi = loaded.genUiRecords {
                    var restoredGenUi: [GenUINativeSource: GenUINativeDraft] = [:]
                    for rec in storedGenUi { restoredGenUi[rec.source] = rec.draft }
                    genUiDrafts = restoredGenUi
                }
                if let storedHeights = loaded.genUiHeights {
                    var restoredHeights: [GenUINativeHeightKey: Double] = [:]
                    for rec in storedHeights { restoredHeights[rec.key] = rec.height }
                    genUiHeights = restoredHeights
                }
                revision = loaded.revision
            } catch {
                failure = "任务卡草稿无法读取：\(error.localizedDescription) 原文件已保留，当前修改尚未保存。"
                storageError = failure
            }
        }
        writer = IOSIntelligentUIStateWriter(
            fileURL: fileURL, writtenRevision: failure == nil ? loaded.revision : 0, loadFailure: failure
        )
    }

    deinit {
        if let observer = backgroundObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    private func startAsyncHydration(fileURL: URL, writer: IOSIntelligentUIStateWriter) {
        hydrationTask = Task { @MainActor [weak self] in
            enum LoadResult: Sendable {
                case missing
                case loaded(
                    drafts: [IOSIntelligentUISource: IOSIntelligentUIDraft],
                    activeSources: [String: IOSIntelligentUISource],
                    genUiDrafts: [GenUINativeSource: GenUINativeDraft],
                    genUiHeights: [GenUINativeHeightKey: Double],
                    revision: Int
                )
                case failed(String)
            }
            let result: LoadResult = await Task.detached(priority: .utility) {
                guard FileManager.default.fileExists(atPath: fileURL.path) else {
                    return .missing
                }
                do {
                    let loaded = try JSONDecoder().decode(
                        IOSIntelligentUIStoredState.self, from: Data(contentsOf: fileURL)
                    )
                    var restored: [IOSIntelligentUISource: IOSIntelligentUIDraft] = [:]
                    for record in loaded.records {
                        guard restored[record.source] == nil else {
                            throw IOSIntelligentUIStorageError(message: "任务卡草稿包含重复来源。")
                        }
                        restored[record.source] = record.draft
                    }
                    let validActive = loaded.activeSources.filter { conversationID, source in
                        source.conversationID == conversationID && restored[source] != nil
                    }
                    var restoredGenUi: [GenUINativeSource: GenUINativeDraft] = [:]
                    for rec in loaded.genUiRecords ?? [] { restoredGenUi[rec.source] = rec.draft }
                    var restoredHeights: [GenUINativeHeightKey: Double] = [:]
                    for rec in loaded.genUiHeights ?? [] { restoredHeights[rec.key] = rec.height }
                    return .loaded(
                        drafts: restored,
                        activeSources: validActive,
                        genUiDrafts: restoredGenUi,
                        genUiHeights: restoredHeights,
                        revision: loaded.revision
                    )
                } catch {
                    return .failed("任务卡草稿无法读取：\(error.localizedDescription) 原文件已保留，当前修改尚未保存。")
                }
            }.value

            guard let self else { return }
            defer { self.hydrationTask = nil }
            switch result {
            case .missing:
                break
            case .loaded(let restored, let validActive, let restoredGenUi, let restoredHeights, let loadedRevision):
                await writer.applyHydratedState(writtenRevision: loadedRevision, loadFailure: nil)
                if self.revision == 0 && self.drafts.isEmpty && self.activeSources.isEmpty && self.genUiDrafts.isEmpty {
                    self.drafts = restored
                    self.activeSources = validActive
                    self.genUiDrafts = restoredGenUi
                    self.genUiHeights = restoredHeights
                    self.revision = loadedRevision
                } else {
                    var mergedDrafts = restored
                    for (source, draft) in self.drafts {
                        mergedDrafts[source] = draft
                    }
                    var mergedActive = validActive
                    for (convId, source) in self.activeSources {
                        mergedActive[convId] = source
                    }
                    var mergedGenUi = restoredGenUi
                    for (source, draft) in self.genUiDrafts {
                        mergedGenUi[source] = draft
                    }
                    var mergedHeights = restoredHeights
                    for (key, h) in self.genUiHeights {
                        mergedHeights[key] = h
                    }
                    self.drafts = mergedDrafts
                    self.activeSources = mergedActive
                    self.genUiDrafts = mergedGenUi
                    self.genUiHeights = mergedHeights
                    self.revision = max(self.revision, loadedRevision) + 1
                    self.scheduleDebouncedCommit()
                }
            case .failed(let message):
                await writer.applyHydratedState(writtenRevision: 0, loadFailure: message)
                self.storageError = message
            }
        }
    }

    func draft(
        for source: IOSIntelligentUISource, definition: IOSIntelligentUICardDefinition
    ) -> IOSIntelligentUIDraft {
        let fingerprint = registeredFingerprint(for: source, definition: definition) ?? ""
        if let draft = drafts[source], draft.definitionFingerprint == fingerprint { return draft }
        return IOSIntelligentUIDraft(
            selectedOptionID: nil, values: [:], definitionFingerprint: fingerprint, revision: 0
        )
    }

    func hasDefinitionChanged(
        for source: IOSIntelligentUISource, definition: IOSIntelligentUICardDefinition
    ) -> Bool {
        guard let stored = drafts[source] else { return false }
        guard let fingerprint = registeredFingerprint(for: source, definition: definition) else { return false }
        return stored.definitionFingerprint != fingerprint
    }

    /// Call at the card lifecycle boundary, rather than computing JSON/hash while rendering.
    func register(source: IOSIntelligentUISource, definition: IOSIntelligentUICardDefinition) {
        guard fingerprints[source]?.definition != definition else { return }
        fingerprints[source] = (definition, Self.definitionFingerprint(definition))
    }

    func activeSource(for conversationID: String) -> IOSIntelligentUISource? {
        activeSources[conversationID]
    }

    func update(
        source: IOSIntelligentUISource, definition: IOSIntelligentUICardDefinition,
        selectedOptionID: String?, values: [String: String]
    ) throws {
        guard source.cardID == definition.cardID else {
            throw IOSIntelligentUIProtocolError(reason: "任务卡来源与内容不一致。")
        }
        if let selectedOptionID, !definition.options.contains(where: { $0.id == selectedOptionID }) {
            throw IOSIntelligentUIProtocolError(reason: "所选方案不在当前任务卡中。")
        }
        let fieldIDs = Set(definition.fields.map(\.id))
        var filteredValues = values.filter { fieldIDs.contains($0.key) && !$0.value.isEmpty }
        if definition.kind == "study", let study = definition.study,
           let rawSession = values[IOSIntelligentUIStudySession.storageKey] {
            let session = try IOSIntelligentUIStudySession.restore(rawSession, definition: study)
            filteredValues[IOSIntelligentUIStudySession.storageKey] = try session.encodedValue()
        }
        register(source: source, definition: definition)
        let current = draft(for: source, definition: definition)
        let contentChanged = current.selectedOptionID != selectedOptionID || current.values != filteredValues
        // Merely rendering an empty card must not create a draft or change the active card.
        guard contentChanged || drafts[source] != nil else { return }
        let definitionChanged = hasDefinitionChanged(for: source, definition: definition)
        guard contentChanged || definitionChanged || activeSources[source.conversationID] != source else { return }
        if contentChanged || definitionChanged {
            drafts[source] = IOSIntelligentUIDraft(
                selectedOptionID: selectedOptionID, values: filteredValues,
                definitionFingerprint: current.definitionFingerprint,
                revision: (drafts[source]?.revision ?? 0) + 1
            )
        }
        activeSources[source.conversationID] = source
        commit()
    }

    func removeConversation(_ conversationID: String) async {
        await removeConversations([conversationID])
    }

    func removeConversations(_ conversationIDs: Set<String>) async {
        if let hydrationTask {
            await hydrationTask.value
        }
        let nextDrafts = drafts.filter { !conversationIDs.contains($0.key.conversationID) }
        let nextActive = activeSources.filter { !conversationIDs.contains($0.key) }
        let nextGenUiDrafts = genUiDrafts.filter { !conversationIDs.contains($0.key.conversationID) }
        guard nextDrafts != drafts || nextActive != activeSources || nextGenUiDrafts != genUiDrafts else { return }
        drafts = nextDrafts
        activeSources = nextActive
        genUiDrafts = nextGenUiDrafts
        fingerprints = fingerprints.filter { !conversationIDs.contains($0.key.conversationID) }
        commit()
    }

    // MARK: - GenUI v2 Native Drafts & Pre-Sizing Height Hints

    func genUiDraft(for source: GenUINativeSource) -> GenUINativeDraft {
        genUiDrafts[source] ?? GenUINativeDraft()
    }

    func updateGenUiField(source: GenUINativeSource, key: String, value: GenUIJSONValue) {
        var current = genUiDrafts[source] ?? GenUINativeDraft()
        guard current.editedValues[key] != value else { return }
        current.editedValues[key] = value
        current.revision += 1
        genUiDrafts[source] = current
        commit()
    }

    func updateGenUiTab(source: GenUINativeSource, nodeID: String, tabID: String) {
        var current = genUiDrafts[source] ?? GenUINativeDraft()
        guard current.tabSelections[nodeID] != tabID else { return }
        current.tabSelections[nodeID] = tabID
        current.revision += 1
        genUiDrafts[source] = current
        commit()
    }

    func resetGenUiDraft(source: GenUINativeSource) {
        guard genUiDrafts.removeValue(forKey: source) != nil else { return }
        commit()
    }

    func genUiMeasuredHeight(surfaceID: String, revision: Int, widthBucket: Int) -> CGFloat? {
        let key = GenUINativeHeightKey(surfaceID: surfaceID, revision: revision, widthBucket: widthBucket)
        return genUiHeights[key].map { CGFloat($0) }
    }

    func recordGenUiMeasuredHeight(surfaceID: String, revision: Int, widthBucket: Int, height: CGFloat) {
        let key = GenUINativeHeightKey(surfaceID: surfaceID, revision: revision, widthBucket: widthBucket)
        let rounded = Double(height.rounded())
        if let existing = genUiHeights[key], abs(existing - rounded) < 2.0 {
            return
        }
        genUiHeights[key] = rounded
        if genUiHeights.count > 128, let firstKey = genUiHeights.keys.first {
            genUiHeights.removeValue(forKey: firstKey)
        }
        scheduleDebouncedCommit()
    }

    /// Explicit submission/tests can wait for the latest local snapshot without main-thread IO.
    func flush() async throws {
        if let hydrationTask {
            await hydrationTask.value
        }
        pendingWriteTask?.cancel()
        pendingWriteTask = nil
        guard let writer else { return }
        let snapshot = storedState()
        do {
            try await writer.write(snapshot)
            if revision == snapshot.revision { storageError = nil }
        } catch {
            if revision == snapshot.revision { storageError = "任务卡修改尚未保存：\(error.localizedDescription)" }
            throw error
        }
    }

    static func definitionFingerprint(_ definition: IOSIntelligentUICardDefinition) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        // The schema contains only finite JSON values (strings, integers, booleans and arrays).
        // Encoding these Codable values cannot fail; keep failure explicit if the schema changes.
        let data: Data
        do { data = try encoder.encode(definition) }
        catch { preconditionFailure("Invalid task-ui Codable schema: \(error)") }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func registeredFingerprint(
        for source: IOSIntelligentUISource, definition: IOSIntelligentUICardDefinition
    ) -> String? {
        if let cached = fingerprints[source], cached.definition == definition { return cached.fingerprint }
        return nil
    }

    private func storedState() -> IOSIntelligentUIStoredState {
        IOSIntelligentUIStoredState(
            revision: revision,
            records: drafts.map { .init(source: $0.key, draft: $0.value) },
            activeSources: activeSources,
            genUiRecords: genUiDrafts.isEmpty ? nil : genUiDrafts.map { .init(source: $0.key, draft: $0.value) },
            genUiHeights: genUiHeights.isEmpty ? nil : genUiHeights.map { .init(key: $0.key, height: $0.value) }
        )
    }

    private func commit() {
        revision += 1
        scheduleDebouncedCommit()
    }

    private func scheduleDebouncedCommit() {
        guard let writer else { return }
        pendingWriteTask?.cancel()
        pendingWriteTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard let self, !Task.isCancelled else { return }
            if let hydrationTask = self.hydrationTask {
                await hydrationTask.value
            }
            guard !Task.isCancelled else { return }
            let snapshot = self.storedState()
            do {
                try await writer.write(snapshot)
                if self.revision == snapshot.revision { self.storageError = nil }
            } catch {
                if self.revision == snapshot.revision { self.storageError = "任务卡修改尚未保存：\(error.localizedDescription)" }
            }
        }
    }
}
