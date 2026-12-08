import SwiftUI
@preconcurrency import Shared

/// Live output model for a running subagent, observed by `ChatToolDetailSheet`.
///
/// The subagent engine (`IOSAgentToolEngine`) streams each turn and pushes the
/// accumulating assistant text here via `ingest`. The sheet shows `text` live and
/// flips off the running spinner on `finish`. When no live model is registered
/// for a tool call (e.g. the run finished before the app session, or it was
/// evicted), the sheet falls back to the stored `tool.output`.
@MainActor
@Observable
final class SubAgentLiveModel {
    let executionId: String?
    private(set) var text: String = ""
    private(set) var isRunning: Bool = true
    @ObservationIgnored private let pendingText = SubAgentLiveTextBuffer()
    @ObservationIgnored private let publicOutputBox = SubAgentLiveOutputSnapshotBox()

    init(executionId: String? = nil) {
        self.executionId = executionId
    }

    /// Latest public-only projection for the detail sheet. This is a locked
    /// value snapshot rather than an Observation property: tool/message
    /// boundaries may arrive off the main actor and the detail sheet polls it
    /// at a bounded rate.
    var publicOutputSnapshot: IOSSubAgentOutputSnapshot? {
        publicOutputBox.value
    }

    nonisolated func replacePublicOutput(_ snapshot: IOSSubAgentOutputSnapshot) {
        publicOutputBox.replace(snapshot)
    }

    /// The provider publishes the full accumulated text for every token. Keep
    /// only the newest snapshot and schedule at most one main-actor publisher,
    /// instead of queueing one UI task per token.
    nonisolated func ingest(_ newText: String) {
        guard pendingText.offer(newText) else { return }
        Task { [weak self, pendingText] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 64_000_000)
                guard let latest = pendingText.takeLatest() else { return }
                await self?.publish(latest)
            }
        }
    }

    func finish() {
        if let latest = pendingText.finish() {
            text = latest
        }
        isRunning = false
    }

    private func publish(_ newText: String) {
        guard isRunning else { return }
        text = newText
    }

    // The engine drives updates; these satisfy the sheet's `.task` / `.onDisappear`.
    func start() async {}
    func stop() {}
}

private final class SubAgentLiveTextBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var pending: String?
    private var publisherScheduled = false
    private var isFinished = false

    /// Returns true only for the update that must start the single publisher.
    func offer(_ text: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !isFinished else { return false }
        pending = text
        guard !publisherScheduled else { return false }
        publisherScheduled = true
        return true
    }

    func takeLatest() -> String? {
        lock.lock()
        defer { lock.unlock() }
        guard !isFinished else { return nil }
        guard let latest = pending else {
            publisherScheduled = false
            return nil
        }
        pending = nil
        return latest
    }

    func finish() -> String? {
        lock.lock()
        defer { lock.unlock() }
        isFinished = true
        publisherScheduled = false
        defer { pending = nil }
        return pending
    }
}

private final class SubAgentLiveOutputSnapshotBox: @unchecked Sendable {
    private let lock = NSLock()
    private var snapshot: IOSSubAgentOutputSnapshot?

    var value: IOSSubAgentOutputSnapshot? {
        lock.lock()
        defer { lock.unlock() }
        return snapshot
    }

    func replace(_ snapshot: IOSSubAgentOutputSnapshot) {
        lock.lock()
        self.snapshot = snapshot
        lock.unlock()
    }
}

/// Process-wide registry linking a subagent dispatch tool call (by `toolCallId`)
/// to its live model, so the chat detail sheet can find the live stream for the
/// capsule the user tapped. The engine path (SubAgentRunner) registers a model
/// when a dispatch starts; the sheet looks it up by the tool's id.
@MainActor
final class SubAgentLiveRegistry {
    static let shared = SubAgentLiveRegistry()

    private var models: [String: SubAgentLiveModel] = [:]
    // Insertion order, for bounded FIFO eviction.
    private var order: [String] = []
    private let maxFinishedCapacity = 12

    func register(toolCallId: String, _ model: SubAgentLiveModel) {
        guard !toolCallId.isEmpty else { return }
        if models[toolCallId] == nil {
            order.append(toolCallId)
        }
        models[toolCallId] = model
        // Evict only the oldest finished entries past the cap, preserving active streams.
        evictFinishedOverflow()
    }

    func handleMemoryWarning() {
        let finishedIDs = order.filter { id in
            guard let model = models[id] else { return true }
            return !model.isRunning
        }
        for id in finishedIDs {
            models.removeValue(forKey: id)
            order.removeAll { $0 == id }
        }
    }

    private func evictFinishedOverflow() {
        var finishedIDs = order.filter { id in
            guard let model = models[id] else { return false }
            return !model.isRunning
        }
        while finishedIDs.count > maxFinishedCapacity {
            let oldest = finishedIDs.removeFirst()
            models.removeValue(forKey: oldest)
            order.removeAll { $0 == oldest }
        }
    }

    func model(forToolCallId id: String) -> SubAgentLiveModel? {
        models[id]
    }

    func model(forToolCallId id: String, executionId: String?) -> SubAgentLiveModel? {
        guard let model = models[id] else { return nil }
        guard let executionId, !executionId.isEmpty else { return model }
        return model.executionId == executionId ? model : nil
    }
}
