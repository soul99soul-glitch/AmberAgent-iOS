import Foundation
import Observation
import UIKit

private struct IOSConversationRecapStoreValues: Codable, Equatable {
    var conversations: [String: ConversationRecap] = [:]
}

enum IOSConversationRecapStoreError: LocalizedError {
    case recoveredCorruptStore(backupName: String?, reason: String)

    var errorDescription: String? {
        switch self {
        case .recoveredCorruptStore(let backupName?, let reason):
            "回顾数据无法读取（\(reason)），已另存为 \(backupName) 并重新开始。"
        case .recoveredCorruptStore(nil, let reason):
            "回顾数据无法读取（\(reason)），且未能另存原文件；新的回顾会覆盖它。"
        }
    }
}

/// Small iOS-only JSON store keyed by conversation ID. Recaps are local-only
/// metadata and are intentionally excluded from conversation backups.
@MainActor
@Observable
final class IOSConversationRecapStore {
    private(set) var revision = 0
    private(set) var storageError: Error?

    private var state = IOSConversationRecapStoreValues()
    @ObservationIgnored private let fileURL: URL
    @ObservationIgnored private let fileManager: FileManager
    @ObservationIgnored private let encoder: JSONEncoder
    @ObservationIgnored private let decoder: JSONDecoder
    @ObservationIgnored private let asyncPersistence: Bool
    @ObservationIgnored private let snapshotFile: DebouncedSnapshotFile?
    @ObservationIgnored private var hasPendingWrite = false
    @ObservationIgnored private var mutationGeneration: UInt64 = 0
    @ObservationIgnored private var hydrationTask: Task<Void, Never>?
    @ObservationIgnored nonisolated(unsafe) private var backgroundObserver: NSObjectProtocol?

    private static func isTemporaryTestURL(_ url: URL) -> Bool {
        let tempPath = FileManager.default.temporaryDirectory.standardizedFileURL.path
        let targetPath = url.standardizedFileURL.path
        return targetPath.hasPrefix(tempPath)
            || targetPath.hasPrefix("/private\(tempPath)")
            || targetPath.contains("/tmp/")
    }

    init(
        fileURL: URL,
        fileManager: FileManager = .default,
        asyncPersistence: Bool? = nil
    ) {
        self.fileURL = fileURL
        self.fileManager = fileManager
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        self.encoder = encoder
        self.decoder = JSONDecoder()
        let useAsync = asyncPersistence ?? !Self.isTemporaryTestURL(fileURL)
        self.asyncPersistence = useAsync
        if useAsync {
            let file = DebouncedSnapshotFile(url: fileURL)
            file.delay = .milliseconds(300)
            self.snapshotFile = file
            startAsyncHydration()
            backgroundObserver = NotificationCenter.default.addObserver(
                forName: UIApplication.didEnterBackgroundNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.flushPendingWritesSync()
                }
            }
        } else {
            self.snapshotFile = nil
            reload()
        }
    }

    deinit {
        if let observer = backgroundObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    func awaitHydrationIfNeeded() async {
        if let hydrationTask {
            await hydrationTask.value
        }
    }

    func flush() async {
        await awaitHydrationIfNeeded()
        if let task = snapshotFile?.pending {
            await task.value
        }
    }

    func flushPendingWritesSync() {
        guard hasPendingWrite, let snapshotFile else { return }
        snapshotFile.cancel()
        hasPendingWrite = false
        do {
            try fileManager.createDirectory(
                at: fileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try encoder.encode(state).write(to: fileURL, options: [.atomic])
        } catch {
            storageError = error
        }
    }

    private func startAsyncHydration() {
        let url = fileURL
        let startGeneration = mutationGeneration
        hydrationTask = Task { @MainActor [weak self] in
            enum LoadOutcome: @unchecked Sendable {
                case missing
                case loaded(IOSConversationRecapStoreValues)
                case corrupt(backupName: String?, reason: String)
            }
            let outcome: LoadOutcome = await Task.detached(priority: .utility) {
                let fm = FileManager.default
                guard fm.fileExists(atPath: url.path) else { return .missing }
                do {
                    let values = try JSONDecoder().decode(
                        IOSConversationRecapStoreValues.self,
                        from: Data(contentsOf: url)
                    )
                    return .loaded(values)
                } catch {
                    let backupURL = url.deletingLastPathComponent()
                        .appendingPathComponent("conversation-recaps-corrupt-\(Int(Date().timeIntervalSince1970)).bak")
                    let moved = (try? fm.moveItem(at: url, to: backupURL)) != nil
                    return .corrupt(
                        backupName: moved ? backupURL.lastPathComponent : nil,
                        reason: error.localizedDescription
                    )
                }
            }.value
            guard let self else { return }
            defer { self.hydrationTask = nil }
            switch outcome {
            case .missing:
                break
            case .loaded(let loaded):
                if self.mutationGeneration == startGeneration {
                    if self.state != loaded {
                        self.state = loaded
                        self.revision &+= 1
                    }
                } else {
                    var merged = loaded
                    for (convId, recap) in self.state.conversations {
                        merged.conversations[convId] = recap
                    }
                    if self.state != merged {
                        self.state = merged
                        self.revision &+= 1
                        self.scheduleDebouncedWrite(merged)
                    }
                }
            case .corrupt(let backupName, let reason):
                self.storageError = IOSConversationRecapStoreError.recoveredCorruptStore(
                    backupName: backupName,
                    reason: reason
                )
            }
        }
    }

    private func scheduleDebouncedWrite(_ next: IOSConversationRecapStoreValues) {
        guard let snapshotFile else { return }
        hasPendingWrite = true
        snapshotFile.schedule(encode: {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            return try encoder.encode(next)
        }, didWrite: { [weak self] _ in
            self?.hasPendingWrite = false
        })
    }

    func recap(for conversationID: String) -> ConversationRecap? {
        state.conversations[conversationID]
    }

    func save(_ recap: ConversationRecap) throws {
        var next = state
        next.conversations[recap.conversationID] = recap
        guard next != state else { return }
        try commit(next)
    }

    func removeConversation(_ conversationID: String) async throws {
        await awaitHydrationIfNeeded()
        guard state.conversations[conversationID] != nil else { return }
        var next = state
        next.conversations.removeValue(forKey: conversationID)
        try commit(next)
    }

    private func reload() {
        guard fileManager.fileExists(atPath: fileURL.path) else { return }
        do {
            state = try decoder.decode(IOSConversationRecapStoreValues.self, from: Data(contentsOf: fileURL))
        } catch {
            let backupURL = fileURL.deletingLastPathComponent()
                .appendingPathComponent("conversation-recaps-corrupt-\(Int(Date().timeIntervalSince1970)).bak")
            let moved = (try? fileManager.moveItem(at: fileURL, to: backupURL)) != nil
            storageError = IOSConversationRecapStoreError.recoveredCorruptStore(
                backupName: moved ? backupURL.lastPathComponent : nil,
                reason: error.localizedDescription
            )
        }
    }

    private func commit(_ next: IOSConversationRecapStoreValues) throws {
        mutationGeneration &+= 1
        if asyncPersistence {
            state = next
            revision &+= 1
            scheduleDebouncedWrite(next)
            return
        }
        try fileManager.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try encoder.encode(next).write(to: fileURL, options: [.atomic])
        state = next
        revision &+= 1
    }
}
