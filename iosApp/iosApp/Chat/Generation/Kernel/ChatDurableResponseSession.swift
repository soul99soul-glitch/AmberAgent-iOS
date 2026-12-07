import Foundation
@preconcurrency import Shared

/// Owns one durable provider, response cursor, and persisted checkpoint gate.
@MainActor
final class ChatDurableResponseSession {
    let provider: ChatKernelDurableTextProvider
    private let backgroundCoordinator: IOSChatBackgroundGenerationCoordinator
    private var cursor: (responseId: String, sequenceNumber: Int64)?
    private var persistedMode: IOSChatBackgroundHandoffMode?
    private var pendingCheckpoint: (responseId: String, task: Task<Bool, Never>)?
    private var isPersistingContinuation = false
    private var checkpointWriteFailed = false
    var hasPersistedOwner: Bool { persistedMode != nil }
    var hasCheckpointInFlight: Bool {
        pendingCheckpoint != nil || isPersistingContinuation
            || (provider.latestResponseId != nil && !checkpointPersisted)
    }
    var requiresRecovery: Bool { checkpointWriteFailed }
    var checkpointPersisted: Bool { persistedMode == .resumeResponse && !checkpointWriteFailed }

    init(host: ChatKernelRunHost, runId: String,
         backgroundCoordinator: IOSChatBackgroundGenerationCoordinator = .shared) {
        self.backgroundCoordinator = backgroundCoordinator
        provider = ChatKernelDurableTextProvider(
            onCheckpoint: { [weak host] responseId, sequenceNumber, requestToken in
                Task { @MainActor in
                    await host?.recordDurableResponseCheckpoint(
                        runId: runId, responseId: responseId,
                        sequenceNumber: sequenceNumber, requestToken: requestToken
                    )
                }
            },
            onDurableDisconnect: { [weak host] message, requestToken, checkpoint in
                Task { @MainActor in
                    await host?.handleDurableDisconnect(
                        runId: runId, message: message, requestToken: requestToken, checkpoint: checkpoint
                    )
                }
            }
        )
    }

    func checkpoint(
        responseId: String,
        sequenceNumber: Int64,
        handoff source: IOSChatBackgroundHandoff,
        requestToken: UUID? = nil
    ) async -> IOSChatBackgroundHandoff? {
        guard !isPersistingContinuation else { return nil }
        if let requestToken, !provider.isCurrentRequest(requestToken) { return nil }
        var handoff = source
        handoff.mode = .resumeResponse
        handoff.responseId = responseId
        handoff.responseSequenceNumber = sequenceNumber
        if persistedMode != .resumeResponse || cursor?.responseId != responseId || checkpointWriteFailed {
            let write: Task<Bool, Never>
            if let pendingCheckpoint {
                guard pendingCheckpoint.responseId == responseId else { return nil }
                write = pendingCheckpoint.task
            } else {
                let snapshot = handoff
                write = Task { @MainActor [weak self, backgroundCoordinator] in
                    let persisted = await backgroundCoordinator.checkpointDurableResponseAsync(snapshot)
                    guard let self else { return false }
                    self.pendingCheckpoint = nil
                    self.checkpointWriteFailed = !persisted
                    if persisted {
                        self.cursor = (responseId, sequenceNumber)
                        self.persistedMode = .resumeResponse
                    }
                    return persisted
                }
                pendingCheckpoint = (responseId, write)
            }
            guard await write.value, !isPersistingContinuation else { return nil }
            if let requestToken, !provider.isCurrentRequest(requestToken) { return nil }
        }
        // Resume replays from event zero. Progress after the first durable cursor stays in memory.
        let latestSequence = cursor?.responseId == responseId
            ? max(cursor?.sequenceNumber ?? sequenceNumber, sequenceNumber) : sequenceNumber
        cursor = (responseId, latestSequence)
        handoff.responseSequenceNumber = latestSequence
        return handoff
    }

    func persistContinuation(_ handoff: IOSChatBackgroundHandoff) async -> Bool {
        // Queued cursor callbacks from the completed request cannot reclaim this round.
        provider.invalidateCompletedRequest()
        isPersistingContinuation = true
        defer { isPersistingContinuation = false }
        if let pendingCheckpoint { _ = await pendingCheckpoint.task.value }
        guard !Task.isCancelled else { return false }
        guard hasPersistedOwner else { return true }
        guard await backgroundCoordinator.checkpointForegroundContinuation(handoff) else {
            checkpointWriteFailed = true
            return false
        }
        cursor = nil
        persistedMode = .continueModel
        checkpointWriteFailed = false
        return true
    }

    func canDetach(handoff: IOSChatBackgroundHandoff?) -> Bool {
        !isPersistingContinuation && checkpointPersisted && handoff?.mode == .resumeResponse
            && handoff?.responseId == cursor?.responseId
    }

    func cancelPendingCheckpoint() {
        pendingCheckpoint?.task.cancel()
    }

    func cancelRemote(handoff: IOSChatBackgroundHandoff?) {
        guard let responseId = provider.latestResponseId ?? pendingCheckpoint?.responseId ?? cursor?.responseId,
              let handoff,
              let openAI = handoff.providerSetting as? ProviderSetting.OpenAI else { return }
        provider.cancelLocalStream()
        _ = try? IOSSharedKmpProviders.openAIBackgroundTransport.cancelBackground(
            providerSetting: openAI,
            responseId: responseId,
            customHeaders: handoff.params.customHeaders,
            onComplete: {},
            onError: { _ in }
        )
    }
}
